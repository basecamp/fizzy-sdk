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
 * A browser hands a manual redirect back as an `opaqueredirect` that hides its
 * target, so the SDK cannot tell where it leads. Every request it sends carries
 * credentials, so it fails closed there rather than let the browser follow.
 */

import { FizzyError } from "./errors.js";
import { bindRequestOptions, requestOptionsFor, retainSignalSources, withCachePolicyValue } from "./request-options.js";
import { CACHE_POLICY, policyOf } from "./cache/cache-policy.js";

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

/** Headers that describe a body, dropped when a redirect turns the request into a GET. */
const BODY_HEADERS = ["content-type", "content-length", "content-encoding", "content-language", "content-location"];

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
  let options = requestOptionsFor(input);
  let request = input;
  for (let hops = 0; ; hops++) {
    // A 307 or 308 sends the body again, so keep a copy before this hop spends it,
    // and release the copy on every way out of the hop that leaves it unread.
    const replay = request.body ? request.clone() : null;
    let outcome: Response | Request;
    try {
      outcome = await hop(request, replay, hops);
    } finally {
      // Not awaited: a tee branch's cancel settles only once the other branch is
      // done, and a fetch that failed may never read the outgoing one.
      if (replay && !replay.bodyUsed) void replay.body?.cancel().catch(() => {});
    }
    if (outcome instanceof Response) {
      if (hops > 0) redirectedResponses.add(outcome);
      return outcome;
    }
    request = outcome;
  }

  /** Sends one hop: the response to hand back, or the request for the next hop. */
  async function hop(request: Request, replay: Request | null, hops: number): Promise<Response | Request> {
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
      throw new FizzyError(
        "usage",
        "Redirect not followed: the browser hides where it leads, so the credentials on this request could leave the Fizzy origin",
      );
    }
    if (!REDIRECT_STATUSES.has(response.status)) return answeredFrom(response, sent.url);
    const location = response.headers.get("Location");
    if (!location) return answeredFrom(response, sent.url);

    await response.body?.cancel().catch(() => {});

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
    if (hops >= MAX_REDIRECTS) {
      throw new FizzyError("network", `Redirected more than ${MAX_REDIRECTS} times`, { retryable: true });
    }

    // The fetch standard's method rewrite: a 303, and a 301 or 302 answering a
    // POST, become a GET without the body.
    const status = response.status;
    const method = request.method.toUpperCase();
    const toGet = status === 303 ? method !== "GET" && method !== "HEAD" : (status === 301 || status === 302) && method === "POST";
    const headers = new Headers(request.headers);
    if (toGet) for (const name of BODY_HEADERS) headers.delete(name);
    // The ETag store's validator names the URL it was stored for, not this
    // one: only that one is dropped. A caller's own If-None-Match (a raw
    // call's, or one an executor request carries) follows the redirect.
    if (storeValidated.has(request)) headers.delete("If-None-Match");
    // The cache policy belongs to the call's method: a write turned into a GET
    // by the redirect stays under default, so it asks for no cache directive
    // (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads").
    if (toGet && options && policyOf(options) !== "default") {
      options = withCachePolicyValue(options, CACHE_POLICY, "default");
    }
    const nextRequest = new Request(next, {
      method: toGet ? "GET" : request.method,
      headers,
      body: toGet || !replay ? null : await replay.arrayBuffer(),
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
