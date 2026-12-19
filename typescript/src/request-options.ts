/**
 * Per-call request options (basecamp-sdk SPEC §13 "Per-Call Request Options").
 *
 * An app that brings its own transport (the `fetch` client option) often
 * needs to tell it something about one call: a cache policy its repository
 * layer chose, a tracing tag, an idempotency key it minted. The SDK cannot
 * know what those mean, so it carries them unread: every generated operation
 * takes a trailing `requestOptions`, and every request that call makes (each
 * retry attempt, each redirect hop, each page a walk follows, each page read)
 * reaches the transport bound to them, readable with {@link requestOptionsFor}.
 *
 * Only `headers`, `configure` and `signal` are interpreted, and of `values`
 * only the SDK's own key, {@link CACHE_POLICY} (basecamp-sdk SPEC §13 "Cache
 * Policy and Reactive Reads"). Every other value is never read, copied onto
 * the request, logged or serialized.
 */

import type { Middleware } from "openapi-fetch";
import { FizzyError } from "./errors.js";
import type { OperationInfo } from "./hooks.js";
import { applyCachePolicyHeader } from "./cache/cache-policy.js";
import { isCarriableIdempotencyKey } from "./fresh-after.js";

/**
 * Options attached to one SDK call and carried to the transport on every
 * request that call makes. The call takes a frozen snapshot of them at its
 * entry (values shallow-copied, each value by reference) and uses only that:
 * changing the object afterwards affects only calls started afterwards.
 * Options never persist past the call.
 *
 * Caller headers, `configure` and `values` are carried by the client
 * createFizzyClient builds, on every request the call makes. A service
 * constructed over any other openapi-fetch client could not carry them past
 * the first request (a walk's later pages go out over the global fetch), so
 * it refuses a call carrying any of them, as `usage` before anything is sent
 * or any hook runs; only `signal` works on any client. Empty `headers` or
 * `values` objects carry nothing and pass.
 */
export interface RequestOptions {
  /**
   * Opaque caller-keyed values the SDK never reads. Key them by a symbol (or
   * string) your own code owns, and read them back inside your `fetch` with
   * {@link requestOptionsFor}. The one exception is the SDK's own key,
   * {@link CACHE_POLICY}, which sets the call's cache policy.
   */
  readonly values?: Readonly<Record<string | symbol, unknown>>;
  /**
   * Extra headers sent on every request the call makes. `Authorization`,
   * `Cookie`, `User-Agent`, `Accept` and `Content-Type` are the SDK's and
   * are refused (case-insensitively) with a `usage` error before anything is
   * sent, as are the transport's framing and routing headers (`Host`,
   * `Content-Length`, `Transfer-Encoding`, `Connection`, `Keep-Alive`,
   * `Upgrade`, `Expect`, `TE`, `Trailer`), names that are not RFC 9110
   * tokens, two names differing only by case, and values containing CR, LF or
   * NUL. A call carrying any caller header makes the ETag cache leave its
   * requests alone (no validator added, no 304 answered from the store).
   */
  readonly headers?: Readonly<Record<string, string>>;
  /**
   * Runs on every attempt, redirect hop and page, after the SDK's last
   * word on the request (auth, User-Agent, caller headers), just before it is
   * handed to the transport. Mutate the request in place, or return a
   * replacement; a replacement to another origin or with another method, or a
   * return that is not a Request, is refused with a `usage` error and nothing
   * is sent. A replacement is sent bound to the call's cancellation (its
   * `signal` and the SDK's timeout), whatever signal it was built with.
   */
  readonly configure?: (request: Request) => Request | void;
  /**
   * Cancels the call: every attempt, the backoff between attempts, and every
   * page a walk fetches.
   */
  readonly signal?: AbortSignal;
}

/**
 * The extra openapi-fetch init a base entry point hands a generated call
 * closure: a per-request middleware that binds the final Request to the
 * call's options, plus the call's signal. Undefined for a call made without
 * options, so an option-less call builds exactly the request it built before
 * request options existed.
 */
export interface RequestCallInit {
  middleware?: Middleware[];
  signal?: AbortSignal;
}

/** Every Request the SDK hands to a transport, mapped to its call's options. */
const bound = new WeakMap<Request, RequestOptions>();

/**
 * The options of the SDK call that produced `request`, for use inside the
 * `fetch` passed to `createFizzyClient`: the call's frozen snapshot, taken
 * when the call began (equal to the options passed then, not the same
 * object). Undefined for a request made without options (or one the SDK did
 * not make).
 *
 * @example
 * ```ts
 * const Trace = Symbol("trace");
 * const client = createFizzyClient({
 *   accessToken,
 *   fetch: (request) => {
 *     const tag = requestOptionsFor(request)?.values?.[Trace];
 *     return tracedFetch(request, tag);
 *   },
 * });
 * await client.boards.list(undefined, { values: { [Trace]: "boards-screen" } });
 * ```
 */
export function requestOptionsFor(request: Request): RequestOptions | undefined {
  return bound.get(request);
}

/** Binds `request` to `options` without applying anything. */
export function bindRequestOptions(request: Request, options: RequestOptions | undefined): void {
  if (options) bound.set(request, snapshotRequestOptions(options)!);
}

/** The per-call snapshots {@link snapshotRequestOptions} made. */
const snapshots = new WeakSet<RequestOptions>();

/**
 * Each per-call snapshot's caller headers, as validated and frozen. Only the
 * snapshots are keys, never a caller's object, so no call can read another
 * call's headers.
 */
const callSnapshots = new WeakMap<RequestOptions, Readonly<Record<string, string>>>();

/**
 * A call's snapshot with the value under `key` replaced: a new frozen
 * snapshot carrying everything else the call's did (its headers as
 * validated). Used to hand an executor the default cache policy on a
 * request that is not a GET (basecamp-sdk SPEC §13).
 */
export function withCachePolicyValue(options: RequestOptions, key: symbol | string, policy: unknown): RequestOptions {
  const base = snapshotRequestOptions(options)!;
  const call: RequestOptions = Object.freeze({
    ...base,
    values: Object.freeze({ ...base.values, [key]: policy }),
  });
  snapshots.add(call);
  const headers = callSnapshots.get(base);
  if (headers) callSnapshots.set(call, headers);
  return call;
}

/**
 * The same call snapshot under another signal, keeping what the SDK recorded
 * about it (its validated headers).
 */
export function withSignal(options: RequestOptions, signal: AbortSignal): RequestOptions {
  const base = snapshotRequestOptions(options)!;
  const call: RequestOptions = Object.freeze({ ...base, signal });
  snapshots.add(call);
  const headers = callSnapshots.get(base);
  if (headers) callSnapshots.set(call, headers);
  return call;
}

/**
 * Validates a call's options and returns the one frozen per-call snapshot the
 * call uses from its entry on: its headers as validated, its values (a
 * shallow copy; each value kept by reference, never read), its configure and
 * its signal. Every request the call makes, every page of a walk and a
 * transport's {@link requestOptionsFor} see this snapshot and never the
 * caller's object. A snapshot passed in is returned as it is.
 *
 * @throws {FizzyError} `usage` for a header the SDK or the transport owns, or
 * one HTTP cannot carry
 */
export function snapshotRequestOptions(options: RequestOptions | undefined): RequestOptions | undefined {
  if (!options || snapshots.has(options)) return options;
  if (typeof options !== "object") {
    throw new FizzyError("usage", "Request options must be an object");
  }
  if (options.configure !== undefined && typeof options.configure !== "function") {
    throw new FizzyError("usage", "Request option configure must be a function");
  }
  const headers = validatedSnapshot(options);
  const values = options.values === undefined ? undefined : Object.freeze({ ...options.values });
  const { configure, signal } = options;
  const call: RequestOptions = Object.freeze({
    ...(headers ? { headers } : {}),
    ...(values ? { values } : {}),
    ...(configure ? { configure } : {}),
    ...(signal ? { signal } : {}),
  });
  snapshots.add(call);
  if (headers) callSnapshots.set(call, headers);
  return call;
}

/**
 * The SDK's own headers. Fizzy adds Cookie to basecamp-sdk's four: CookieAuth
 * sends the session as `Cookie: session_token=…`, so a caller Cookie would
 * replace or ride along with the credential, under either auth strategy.
 */
const OWNED_HEADERS = new Set(["authorization", "cookie", "user-agent", "accept", "content-type"]);
// RFC 9110 §5.6.2 token.
const TOKEN = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;
const UNSAFE_VALUE = /[\r\n\0]/;
// Framing and routing are the transport's. One list in every SDK, whatever a
// given stack would let through: a stack that refuses one mid-send fails as a
// network error that is retried, and one that sends it lets a caller reframe
// or reroute the request.
const TRANSPORT_HEADERS = new Set([
  "host", "content-length", "transfer-encoding", "connection", "keep-alive", "upgrade", "expect", "te", "trailer",
]);

/** Validates `options`' caller headers and returns a frozen copy of them. */
function validatedSnapshot(options: RequestOptions): Readonly<Record<string, string>> | undefined {
  if (options.headers === undefined) return undefined;
  if (typeof options.headers !== "object" || options.headers === null) {
    throw new FizzyError("usage", "Request option headers must be an object of header names to values");
  }
  const seen = new Set<string>();
  // No prototype: a header named __proto__ (a valid token) is an own entry,
  // where assignment on a plain object would set the prototype and drop it.
  const snapshot: Record<string, string> = Object.create(null) as Record<string, string>;
  for (const [name, value] of Object.entries(options.headers)) {
    if (!TOKEN.test(name)) {
      throw new FizzyError("usage", `Request option header name is not a valid HTTP token: ${JSON.stringify(name)}`);
    }
    const lower = name.toLowerCase();
    if (OWNED_HEADERS.has(lower)) {
      throw new FizzyError(
        "usage",
        `Request option header ${name} is set by the SDK and cannot be overridden`,
        { hint: "Use configure to change an SDK-owned header deliberately." },
      );
    }
    // Two names differing only by case are one HTTP header; which value would
    // win is an accident of iteration order, so neither is chosen.
    if (seen.has(lower)) {
      throw new FizzyError("usage", `Request option header ${name} is given more than once (header names are case-insensitive)`);
    }
    seen.add(lower);
    if (TRANSPORT_HEADERS.has(lower)) {
      throw new FizzyError("usage", `Request option header ${name} is managed by the HTTP transport (framing or routing) and cannot be set per call`);
    }
    if (typeof value !== "string") {
      throw new FizzyError("usage", `Request option header ${name} has a non-string value (${value === null ? "null" : typeof value})`);
    }
    if (UNSAFE_VALUE.test(value)) {
      throw new FizzyError("usage", `Request option header ${name} has a value containing CR, LF or NUL`);
    }
    // A caller's Idempotency-Key is sent exactly as given, bare or quoted;
    // only a value no header can carry as a key is refused, before anything
    // is sent on any request (basecamp-sdk SPEC §13 "The key.").
    if (lower === "idempotency-key" && !isCarriableIdempotencyKey(value)) {
      throw new FizzyError("usage", "Request option header Idempotency-Key is not a key a header can carry: 1 to 257 characters, each 0x20 to 0x7E", {
        hint: "Pass the key you persisted, bare or quoted, with no control or non-ASCII characters.",
      });
    }
    // Anything else the platform's Headers refuses (a character above U+00FF,
    // say) is refused here too, as usage, rather than as a TypeError from
    // inside the first attempt. The value is not quoted.
    try {
      new Headers().set(name, value);
    } catch {
      throw new FizzyError("usage", `Request option header ${name} has a value HTTP cannot carry`);
    }
    snapshot[name] = value;
  }
  return Object.freeze(snapshot);
}

/** The openapi-fetch clients createFizzyClient built: the only ones that apply caller headers and configure. */
const sdkClients = new WeakSet<object>();

/** Marks `client` as built by createFizzyClient, whose send path applies a call's options. */
export function markSdkClient(client: object): void {
  sdkClients.add(client);
}

/**
 * Whether `client` was built by createFizzyClient. A service over any other
 * openapi-fetch client refuses a call whose options would change the request.
 */
export function isSdkClient(client: object): boolean {
  return sdkClients.has(client);
}

/**
 * Refuses, with a `usage` error, caller headers the SDK owns or that the HTTP
 * stack cannot send safely. Called once per call, before any request.
 */
export function validateRequestOptions(options: RequestOptions | undefined): void {
  snapshotRequestOptions(options);
}

/** The caller headers this call sends: the snapshot's, never a live object. */
function callerHeaders(options: RequestOptions): Readonly<Record<string, string>> | undefined {
  return callSnapshots.get(options) ?? validatedSnapshot(options);
}

/** The names of the call's caller headers as validated (and sent). */
export function callerHeaderNames(options: RequestOptions | undefined): string[] {
  const headers = options ? callerHeaders(options) : undefined;
  return headers ? Object.keys(headers) : [];
}

/**
 * Whether the ETag cache steps aside for a call: it set configure, which can
 * rewrite what the cache key names, or any caller header (a caller
 * If-None-Match or If-Modified-Since is its own conditional GET, and any other
 * header can change the representation the cache would store).
 */
export function cacheStepsAside(options: RequestOptions | undefined): boolean {
  return changesRequest(options);
}

/**
 * Whether a call's options need the client createFizzyClient builds: caller
 * headers or configure (which change the request), or any value (which only
 * its transport path carries to every request, a walk's later pages
 * included). Symbol keys count, as values are keyed by symbol. Only a signal
 * does not.
 */
export function needsSdkClient(options: RequestOptions | undefined): boolean {
  return changesRequest(options) || (options?.values !== undefined && Reflect.ownKeys(options.values).length > 0);
}

/** Whether a call's options change the request sent: caller headers or configure. */
function changesRequest(options: RequestOptions | undefined): boolean {
  return options?.configure !== undefined || callerHeaderNames(options).length > 0;
}

/**
 * The init a base entry point passes to a generated call closure: a
 * per-request middleware that runs after the client's own (auth, hooks,
 * cache, retry) and binds the final Request to the call's options, plus the
 * signal. Undefined for a call without options.
 */
export function requestCallInit(
  options: RequestOptions | undefined,
  operation?: OperationInfo,
): RequestCallInit | undefined {
  if (!options && !operation) return undefined;
  // Only a snapshot is ever bound: a caller's object reaching here is
  // snapshotted (and validated) now, once, for every request the call makes.
  const call = snapshotRequestOptions(options);
  const binder: Middleware = {
    onRequest({ request }) {
      if (operation) operations.set(request, operation);
      if (!call) return undefined;
      bound.set(request, call);
      return undefined;
    },
  };
  return call?.signal ? { middleware: [binder], signal: call.signal } : { middleware: [binder] };
}

/**
 * The operation each request a generated call built was built for: handed
 * to an executor as `ExecutorRequest.operation`, and read to tell which POSTs
 * carry an `Idempotency-Key`.
 */
const operations = new WeakMap<Request, OperationInfo>();

/** The operation `request` was built for, when the SDK bound one. */
export function operationFor(request: Request): OperationInfo | undefined {
  return operations.get(request);
}

/**
 * Refuses `configure` under an app executor, as `usage` before the executor
 * is called: it is a hook on the SDK's own `Request`, and an app executor
 * sends what it builds from the `ExecutorRequest`, so the edit would be lost
 * or, worse, half-applied.
 */
export function refuseConfigureUnderExecutor(options: RequestOptions | undefined): void {
  if (options?.configure !== undefined) {
    throw new FizzyError(
      "usage",
      "Request option configure is not available on a client with a request executor",
      { hint: "Change the request inside your executor; caller headers and values still reach it." },
    );
  }
}

/**
 * Runs a call's `configure` alone on a request whose headers are already the
 * complete set (the default executor's: an `ExecutorRequest`'s headers carry
 * the caller's), binding the request to send to the options.
 */
export function applyConfigure(request: Request, options: RequestOptions | undefined): Request {
  if (!options) return request;
  const call = snapshotRequestOptions(options)!;
  const final = call.configure ? runConfigure(request, call.configure) : request;
  bound.set(final, call);
  return final;
}

/**
 * Applies a call's options to one SDK-built request, just before it goes to
 * the transport: a copy of the request (the one the SDK holds keeps the
 * headers it built, so a retry rebuilds from them), the caller's headers set
 * on it (replacing same-named non-owned headers), then `configure`; binds
 * the request actually sent and returns it. A request without options is
 * returned as it is.
 *
 * `configure` may change anything but the request's origin and method: a
 * replacement to another scheme, host or port would carry the credential the
 * SDK set there, and retry eligibility and the cache were decided for the
 * method, so either is refused as `usage` and nothing is sent. So is a
 * return that is neither undefined nor a Request.
 *
 * Caller headers and `configure` are applied only to a request on `origin`,
 * the API origin. The request handed here is the one every client middleware
 * left, and one added with `client.use()` can replace it with a request to
 * anywhere: a call carrying either is then refused as `usage`, before
 * `configure` runs and with nothing sent, so neither the caller's headers nor
 * what `configure` would add leave the origin.
 */
export function applyRequestOptions(request: Request, options: RequestOptions | undefined, origin: string): Request {
  if (!options) return request;
  const call = snapshotRequestOptions(options)!;
  if (changesRequest(call) && new URL(request.url).origin !== origin) {
    throw new FizzyError(
      "usage",
      `Request options with headers or configure apply only to requests on the API origin; this request goes to ${new URL(request.url).origin}`,
      { hint: "A client middleware moved the request off the API origin; send it without per-call headers or configure." },
    );
  }
  const copy = retainSignalSources(new Request(request, { headers: new Headers(request.headers) }), request);
  // The cache policy's Cache-Control, before the caller's headers so that a
  // caller Cache-Control replaces it (basecamp-sdk SPEC §13 "No SDK store").
  applyCachePolicyHeader(copy, call);
  const headers = callerHeaders(call);
  if (headers) {
    for (const [name, value] of Object.entries(headers)) copy.headers.set(name, value);
  }
  const final = call.configure ? runConfigure(copy, call.configure) : copy;
  bound.set(final, call);
  return final;
}

/** What each Request the SDK derives keeps alive: see {@link retainSignalSources}. */
const signalSources = new WeakMap<Request, readonly Request[]>();

/**
 * Keeps `sources` alive for as long as `derived` is, and returns `derived`.
 * A Request built over another's signal follows it only weakly (undici links
 * a signal to its followers by WeakRef), so when the SDK derives the request
 * it sends from one nothing else holds (the auth middleware's rebuild, the
 * options copy, configure's replacement), garbage collection
 * can take that one mid-send, and an abort of the call's signal, or the
 * timeout, then never reaches the request in flight.
 */
export function retainSignalSources(derived: Request, ...sources: Request[]): Request {
  // Added to, never replaced: a request retained by one step and retained
  // again by another keeps both links.
  const held = signalSources.get(derived);
  signalSources.set(derived, held ? [...held, ...sources] : sources);
  return derived;
}

/** Runs `configure` and returns the request to send, refusing a bad return. */
function runConfigure(request: Request, configure: (request: Request) => Request | void): Request {
  const origin = new URL(request.url).origin;
  // Exactly as the SDK built it: HTTP methods are case-sensitive, and fetch
  // uppercases only DELETE, GET, HEAD, OPTIONS, POST and PUT, so a
  // replacement built with "patch" goes out as "patch".
  const method = request.method;
  const replaced: unknown = configure(request);
  if (replaced !== undefined && !(replaced instanceof Request)) {
    throw new FizzyError(
      "usage",
      "Request option configure must return undefined or a Request",
      { hint: "Mutate the request in place, or return a replacement Request." },
    );
  }
  const final = (replaced as Request | undefined) ?? request;
  if (new URL(final.url).origin !== origin) {
    throw new FizzyError("usage", "Request option configure may not change the request's origin (scheme, host or port)");
  }
  // Retry eligibility and the cache were decided for this method: a GET's
  // retries applied to a write would repeat it when a response is lost.
  if (final.method !== method) {
    throw new FizzyError("usage", "Request option configure may not change the request's method");
  }
  // A replacement built afresh (new Request(url, { headers })) has a signal of
  // its own that nothing aborts: the call's (its caller's signal and the SDK's
  // timeout, on the request configure was handed) must still cancel what is
  // sent. A signal the replacement carries is kept too.
  return final === request
    ? final
    : retainSignalSources(new Request(final, { signal: eitherAborts(request.signal, final.signal) }), request, final);
}

/**
 * A signal that aborts when either does, with that one's reason. Hand-rolled:
 * AbortSignal.any needs Node 20.3, and the package supports 20.0.
 */
export function eitherAborts(a: AbortSignal, b: AbortSignal): AbortSignal {
  const controller = new AbortController();
  for (const signal of [a, b]) {
    if (signal.aborted) {
      controller.abort(signal.reason);
      return controller.signal;
    }
  }
  // Whichever aborts first detaches both: a reused signal (a caller's, across
  // sends) keeps no listener once the other (a send's timeout) has fired.
  const onAbort = (event: Event): void => {
    a.removeEventListener("abort", onAbort);
    b.removeEventListener("abort", onAbort);
    controller.abort((event.target as AbortSignal).reason);
  };
  a.addEventListener("abort", onAbort);
  b.addEventListener("abort", onAbort);
  return controller.signal;
}
