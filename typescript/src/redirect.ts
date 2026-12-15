/**
 * Redirects, followed by the SDK rather than by fetch.
 *
 * fetch's own redirect handling copies every header of the request onto the next
 * hop. Off the origin undici drops Authorization and Cookie, but any other header an
 * auth strategy sets goes along, and a browser keeps them all. So every request the
 * SDK sends goes out with `redirect: "manual"` and the SDK follows a redirect itself
 * only while it stays on the origin the credentials belong to. A hop off that origin
 * is refused before anything is sent there: Fizzy's API never redirects off its
 * origin.
 *
 * Only a read (GET or HEAD) is ever followed (basecamp-sdk SPEC §13 "Redirect
 * Handling"). A redirect answering a write is never the write the caller asked
 * for: resending a PATCH to the Location applies it to another resource, and
 * turning a 301, 302 or 303 into a GET reads that resource back as the
 * write's answer though nothing was written. So after the origin checks
 * above, which come first for every method, a write's 3xx is its answer: a
 * non-retryable `api_error` carrying its status and request id, with nothing
 * sent to the Location.
 *
 * A browser hands a manual redirect back as an `opaqueredirect` that hides its
 * target, so the SDK cannot tell where it leads. Every request it sends carries
 * credentials, so it fails closed there rather than let the browser follow: a
 * read's as a usage error, a write's as a non-retryable `api_error` (the
 * browser hides its status), so the retry loop never resends the write.
 */

import { FizzyError } from "./errors.js";
import { linkOrigin } from "./pagination-utils.js";
import { bindRequestOptions, requestOptionsFor, retainSignalSources } from "./request-options.js";

/** Responses answering a request the SDK followed at least one redirect for. */
const redirectedResponses = new WeakSet<Response>();

/**
 * Whether `response` answers a request the SDK followed a redirect for. The
 * ETag store neither stores nor answers from such a response: it answers
 * another URL than the one the entry is keyed on.
 */
export function wasRedirected(response: Response): boolean {
  return redirectedResponses.has(response);
}

/** Requests carrying a validator the ETag store set (not one the caller sent). */
const storeValidated = new WeakSet<Request>();

/**
 * Marks `request`'s If-None-Match as the ETag store's: it names the URL the
 * entry was stored for, so a redirect drops it from the next hop. A caller's
 * own validator is never marked, and follows the redirect.
 */
export function markStoreValidator(request: Request): void {
  storeValidated.add(request);
}

/**
 * Whether `request`'s If-None-Match is the ETag store's (see
 * {@link markStoreValidator}). An unmarked one is the caller's own.
 */
export function hasStoreValidator(request: Request): boolean {
  return storeValidated.has(request);
}

const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);

/** How many redirects one request may go through before the SDK gives up on it. */
export const MAX_REDIRECTS = 10;

/** Whether a request is a read: the only kind the SDK follows a redirect for. */
function isRead(method: string): boolean {
  const upper = method.toUpperCase();
  return upper === "GET" || upper === "HEAD";
}

/**
 * What a client does to each hop just before it goes to the transport: applies
 * the call's options bound to the request (caller headers, then configure) and
 * returns the request to send.
 */
export type PrepareHop = (request: Request) => Request;

/**
 * Sends `request` and follows the redirects it is answered with, as long as each one
 * stays on `origin`. Refuses a hop anywhere else with a usage error naming only the
 * target's origin, since a redirect's path and query can be signed.
 *
 * `input` is the SDK's own request, before the call's options are applied:
 * `prepare` applies them to every hop, the first included, so a configure that
 * signs the URL signs each hop's own URL. Each next hop is built from the
 * previous hop's SDK request, never from what configure made of it.
 */
export async function fetchOnOrigin(
  origin: string,
  input: Request,
  fetchImpl: typeof fetch = globalThis.fetch,
  prepare?: PrepareHop,
): Promise<Response> {
  // Every request handed to the transport, each hop's included, carries the
  // call's options (requestOptionsFor), as the one the SDK built did.
  const options = requestOptionsFor(input);
  let request = input;
  for (let hops = 0; ; hops++) {
    // Only a read is ever followed, so no hop resends a body and none is kept.
    const outcome = await hop(request, hops);
    if (outcome instanceof Response) {
      if (hops > 0) redirectedResponses.add(outcome);
      return outcome;
    }
    request = outcome;
  }

  /**
   * Drops a redirect's body. Not awaited: a transport may keep the other
   * branch of a tee, and a branch's cancel settles only once both are done.
   */
  function discard(response: Response): void {
    void response.body?.cancel().catch(() => {});
  }

  /** Sends one hop: the response to hand back, or the request for the next hop. */
  async function hop(request: Request, hops: number): Promise<Response | Request> {
    // Each request derived here follows its source's signal only weakly
    // (retainSignalSources): `built` holds this hop's request, and the next
    // hop holds this one, so the request in flight keeps the whole chain back
    // to the caller's request reachable, and an abort reaches it however many
    // hops in.
    const built = retainSignalSources(new Request(request, { redirect: "manual" }), request);
    bindRequestOptions(built, options);
    const sent = manualRedirects(prepare ? prepare(built) : built);
    const response = await fetchImpl(sent);

    if (response.type === "opaqueredirect") {
      // A write's redirect is its answer, never a network blip: non-retryable,
      // so the retry loop never resends the write. The browser hides its status.
      if (!isRead(request.method)) {
        throw new FizzyError(
          "api_error",
          `A redirect answering a ${request.method.toUpperCase()} request was not followed: the SDK does not follow a redirect of a write (the platform hides its status)`,
          { retryable: false },
        );
      }
      throw new FizzyError(
        "usage",
        "Redirect not followed: the browser hides where it leads, so the credentials on this request could leave the Fizzy origin",
      );
    }
    // A transport that follows redirects anyway (one that ignores the
    // request's redirect mode) hands back the answer of wherever it ended up,
    // marked redirected. Off the origin, that is not the API's answer:
    // refused, naming the origin only. Whatever the request carried has
    // already gone there; what is stopped is taking that origin's answer as
    // the call's. A response not marked redirected is left alone: a transport
    // may answer through a proxy whose URL it reports.
    const answered = response.redirected && response.url ? linkOrigin(response.url) : undefined;
    if (answered !== undefined && answered !== origin) {
      discard(response);
      throw new FizzyError(
        "usage",
        `Response from ${answered} refused: the transport followed a redirect off the Fizzy origin`,
      );
    }
    if (!REDIRECT_STATUSES.has(response.status)) return answeredFrom(response, sent.url);
    const location = response.headers.get("Location");
    if (!location) {
      // A read's 3xx with nowhere to go is its answer. A write's is still
      // the write's terminal answer, Location or not: handed back, a retry
      // policy listing its status would resend the write.
      if (isRead(request.method)) return answeredFrom(response, sent.url);
      discard(response);
      const status = response.status;
      throw new FizzyError(
        "api_error",
        `A ${status} redirect with no Location was not followed: the SDK does not follow a redirect of a ${request.method.toUpperCase()} request`,
        { httpStatus: status, retryable: false, requestId: response.headers.get("X-Request-Id") ?? undefined },
      );
    }

    discard(response);

    let next: URL;
    try {
      // Against the URL this hop went to, which configure may have moved
      // (on the origin); the next hop's headers, method and body still come
      // from the SDK's request.
      next = new URL(location, sent.url);
    } catch {
      throw new FizzyError("usage", "Redirect to an unparsable Location refused");
    }
    if (next.origin !== origin) {
      throw new FizzyError("usage", `Redirect off the Fizzy origin to ${next.origin} refused`);
    }
    if (next.username || next.password) {
      throw new FizzyError("usage", "Redirect to a URL carrying credentials refused");
    }
    // A write is never followed, on any origin: its 3xx is its answer, with
    // its status and request id. The message names the Location's origin
    // only; its path or query may be signed.
    if (!isRead(request.method)) {
      const status = response.status;
      throw new FizzyError(
        "api_error",
        `A ${status} redirect to ${next.origin} was not followed: the SDK does not follow a redirect of a ${request.method.toUpperCase()} request`,
        { httpStatus: status, retryable: false, requestId: response.headers.get("X-Request-Id") ?? undefined },
      );
    }
    if (hops >= MAX_REDIRECTS) {
      throw new FizzyError("network", `Redirected more than ${MAX_REDIRECTS} times`, { retryable: true });
    }

    // A read keeps its method on every redirect status (the fetch standard
    // rewrites only a non-GET/HEAD method), and carries no body.
    const headers = new Headers(request.headers);
    // The ETag store's validator names the URL it was stored for, not this
    // one: only that one is dropped. A caller's own If-None-Match (a raw
    // call's, or one an executor request carries) follows the redirect.
    if (storeValidated.has(request)) headers.delete("If-None-Match");
    const nextRequest = new Request(next, {
      method: request.method,
      headers,
      signal: request.signal,
    });
    retainSignalSources(nextRequest, request);
    bindRequestOptions(nextRequest, options);
    return nextRequest;
  }
}

/**
 * `response`, with `url` the URL its hop was actually sent to when it has
 * none. A Response a custom fetch builds (new Response(...), Response.json(...))
 * has an empty url, and this is the one place that knows where it came from:
 * the request handed to the transport, after configure and after every
 * redirect, for each attempt, page and page read alike. Everything that reads
 * the url afterwards (a walk's or a page read's relative next link, the ETag
 * cache's copy, a client middleware) sees that URL, never the one the SDK
 * first built. Configurable, as a reused Response may be answered again; one
 * that cannot take the property is handed back as it is.
 */
function answeredFrom(response: Response, url: string): Response {
  if (!response.url) {
    try {
      Object.defineProperty(response, "url", { value: url, configurable: true });
    } catch {
      // Frozen or sealed: left without a url.
    }
  }
  return response;
}

/**
 * `request`, sent with redirects left to the SDK. A configure replacement built
 * afresh (new Request(url, ...)) follows redirects by default, which would let
 * fetch follow one off the origin; it is re-made manual, bound to the same options.
 */
function manualRedirects(request: Request): Request {
  if (request.redirect === "manual") return request;
  const manual = retainSignalSources(new Request(request, { redirect: "manual" }), request);
  bindRequestOptions(manual, requestOptionsFor(request));
  return manual;
}

/**
 * A fetch that keeps every redirect on `baseUrl`'s origin, for openapi-fetch and the
 * SDK's own calls, running `prepare` on each hop (see {@link fetchOnOrigin}).
 */
export function sameOriginFetch(
  baseUrl: string,
  fetchImpl?: typeof fetch,
  prepare?: PrepareHop,
): (input: Request) => Promise<Response> {
  const origin = new URL(baseUrl).origin;
  return (input) => fetchOnOrigin(origin, input, fetchImpl, prepare);
}

/**
 * Refuses, as a usage error, a request whose URL is off `apiOrigin`, before any
 * credential is set on it or anything is sent: every request the SDK sends
 * carries the client's credential (bearer Authorization or the session Cookie),
 * and it goes to the API origin only. A per-call `baseUrl` on the raw client, or
 * a URL handed to a walk, could otherwise name any host. There is no localhost
 * carve-out, as the redirect check has none. The message names origins only,
 * never the URL, whose path or query can be signed.
 */
export function refuseOffApiOrigin(url: string, apiOrigin: string): void {
  let target: URL | undefined;
  try {
    target = new URL(url);
  } catch {
    target = undefined;
  }
  if (target !== undefined && target.origin === apiOrigin && !target.username && !target.password) return;
  const where = target === undefined
    ? "an unparsable URL"
    : target.protocol === "http:" || target.protocol === "https:" ? target.origin : `a ${target.protocol} URL`;
  throw new FizzyError(
    "usage",
    `Request off the Fizzy origin refused: ${where} is not ${apiOrigin}; credentials are sent to the API origin only`,
  );
}
