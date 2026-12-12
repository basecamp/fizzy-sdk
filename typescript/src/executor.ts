/**
 * The request executor seam (basecamp-sdk SPEC §13 "Request Executor").
 *
 * A Transport (the `fetch` client option) sits below the SDK's own auth,
 * retry and cache loop, so an app with a network runtime of its own (a disk
 * cache, an auth layer that refreshes and replays, a per-method retry policy)
 * would stack its policy on the SDK's. The executor is the seam above that
 * loop: generated operations describe each request, and the executor decides
 * how to send it. A client built with one hands it every API request exactly
 * once and adds no auth, retry, ETag cache or timeout of its own.
 *
 * {@link defaultExecutor} is the SDK's own stack as an executor, for an app
 * that wants to wrap it (to log, or to route some operations elsewhere).
 */

import { FizzyError, Errors, noteCacheDirective, isOnlyIfCachedMiss } from "./errors.js";
import type { OperationInfo } from "./hooks.js";
import { type AuthStrategy, bearerAuth } from "./auth-strategy.js";
import { authenticate } from "./credentials.js";
import { directive, policyOf } from "./cache/cache-policy.js";
import { fetchOnOrigin } from "./redirect.js";
import { assertCredentialBaseUrl, isLocalhost, normalizeDevelopmentHttpHosts } from "./security.js";
import { applyConfigure, bindRequestOptions, eitherAborts, requestOptionsFor, type RequestOptions } from "./request-options.js";
import { calculateBackoffDelay, downloadRetryAfterMs, metadata, retryConfigFor, retryDelay, sleepUnlessAborted, type RetryConfig } from "./retry.js";

/**
 * Where a body's bytes come from: bytes, a `Blob` (or `File`), or a function
 * opening a fresh stream. The function may be called again for a resend (a
 * retry, a 307/308), so it must start from the first byte each time.
 */
export type RequestBodySource = Uint8Array | Blob | (() => ReadableStream<Uint8Array>);

/** A request body as an executor receives it. */
export interface RequestBody {
  source: RequestBodySource;
  /** The body's length in bytes, when known (a stream's is otherwise unknown). */
  length?: number;
  /** Upload progress: bytes sent so far and the total, when known. */
  onProgress?: (sent: number, total: number | undefined) => void;
}

/** A body as the executor receives it: a {@link RequestBody} with its content type. */
export interface ExecutorRequestBody extends RequestBody {
  contentType: string;
}

/**
 * One API request, as the SDK hands it to an executor. Fizzy's operations
 * send JSON, so a client hands every body over as bytes (`source` a
 * `Uint8Array`); the other sources are for an executor called directly.
 */
export interface ExecutorRequest {
  /** What the call is (the same value the operation hooks see). */
  operation: OperationInfo;
  /** The method the SDK built; never changed after this point. */
  method: string;
  /** Absolute, on the API origin (a walk's next page: same-origin, checked). */
  url: string;
  /**
   * User-Agent, Accept, Content-Type and the caller's validated headers. Never Authorization,
   * and never Cookie but the one a `MagicLinkFlow` sends on a {@link skipAuth} request (the
   * pending token on redeem, the session on completeSignup): the flow's state, not a
   * credential the executor could hold.
   */
  headers: Headers;
  body: ExecutorRequestBody | null;
  /** Whether resending it after a lost answer is safe. */
  idempotent: boolean;
  /**
   * Send without the client's auth strategy. `MagicLinkFlow` sets it on every request it
   * makes: sign-in is pre-authentication bootstrap, so the only credential on the wire is
   * the flow's own `Cookie` in {@link headers} (none on createSession, exactly the pending
   * token on redeem, the session it was handed on completeSignup). False, or absent, for
   * every generated operation called normally.
   *
   * {@link defaultExecutor} honours it: it runs no auth strategy on any attempt or redirect
   * hop and sends the request's own Cookie as given, with every other protection unchanged.
   * An app executor that does its own auth should honour it too: send no session
   * credentials (no Authorization, no session Cookie of its own) when it is true.
   */
  skipAuth?: boolean;
  /**
   * The operation's own retry policy, read-only: what the default executor
   * would do. The SDK never retries under an app executor and does not check
   * what the executor does with it.
   */
  readonly retryPolicy: RetryPolicy;
  /** The call's options, values untouched (the call's frozen snapshot). */
  requestOptions: RequestOptions;
  /**
   * The call's cancellation: `requestOptions.signal` when the call passed
   * one, otherwise the signal of the request the call built, which carries a
   * `client.raw` call's `RequestInit.signal` (and never aborts when the call
   * gave none). Honor it as the platform's fetch does.
   */
  signal: AbortSignal | undefined;
}

/**
 * An operation's retry policy, from the same per-operation metadata the SDK's
 * own stack uses. `maxAttempts` is 1 when the request is not retry-eligible
 * (not idempotent). A `Retry-After` on a retried 429 replaces the computed
 * delay.
 */
export interface RetryPolicy {
  readonly maxAttempts: number;
  /** Statuses the default executor retries. */
  readonly retryOn: readonly number[];
  readonly baseDelayMs: number;
  readonly backoff: "exponential" | "linear" | "constant";
}

/** The retry policy for an operation, by name, as the default stack would apply it. */
export function retryPolicyFor(operation: string, idempotent: boolean): RetryPolicy {
  const declared = retryConfigFor(operation);
  return Object.freeze({
    maxAttempts: idempotent ? declared.maxAttempts : 1,
    retryOn: Object.freeze([...declared.retryOn]),
    baseDelayMs: declared.baseDelayMs,
    backoff: declared.backoff,
  });
}

/**
 * Sends one API request and returns the final response, whatever its status:
 * an integer from 200 to 599. Anything else is refused with `usage`, naming
 * it, before the SDK maps anything.
 *
 * Throw {@link CacheMissError} for an `only-if-cached` request it cannot
 * answer (or return a 504), {@link TimeoutError} when it gave up waiting, and
 * let an abort of `request.signal` reject as the platform does. Any other
 * throw is the app's own error and reaches the caller as thrown: the same
 * instance, unwrapped. A `Response` built by hand has an empty `url`; the
 * SDK then takes `request.url` as where it came from.
 */
export interface RequestExecutor {
  (request: ExecutorRequest): Promise<Response>;
  /**
   * Whether this executor calls a body's `onProgress` as bytes go out;
   * absent means false. Set it as a property on the function.
   */
  readonly supportsUploadProgress?: boolean;
}

/** Where {@link markNotModified} records the mark; shared across copies of the SDK. */
const NOT_MODIFIED: unique symbol = Symbol.for("@37signals/fizzy.notModified");

/**
 * Marks a response an executor returns as a revalidation (basecamp-sdk SPEC
 * §13 "Revalidated responses"): its cache sent validators, the origin
 * answered *this* request 304, and the response is the stored 200. Not for a
 * response the cache served as fresh without asking the origin, nor for a
 * cache-only answer: set wrongly, it hides a change. Returns the same response.
 *
 * The SDK reads it on a GET answered 2xx only: `client.observe` and
 * `client.observePages` count it as their store's 304, and the request hooks
 * report it as `fromCache`. The mark rides on this response object alone, so
 * a wrapper that builds a new response decides for itself.
 *
 * @example
 * ```ts
 * if (answer.status === 304) return markNotModified(storedResponse(entry));
 * ```
 */
export function markNotModified(response: Response): Response {
  Object.defineProperty(response, NOT_MODIFIED, { value: true, configurable: true });
  return response;
}

/** Whether an executor marked `response` with {@link markNotModified}. */
export function isNotModified(response: Response): boolean {
  return (response as Response & { [NOT_MODIFIED]?: boolean })[NOT_MODIFIED] === true;
}

/** An executor's typed miss: a cache-only read found nothing stored. Maps to `cache_miss`. */
export class CacheMissError extends Error {
  constructor(message = "Nothing is cached for this request") {
    super(message);
    this.name = "CacheMissError";
  }
}

/** An executor gave up waiting. Maps to a retryable `network` error. */
export class TimeoutError extends Error {
  constructor(message = "The request timed out") {
    super(message);
    this.name = "TimeoutError";
  }
}

/**
 * What a client makes of an executor's throw. Only the outcomes the seam
 * defines are translated: {@link CacheMissError} becomes `cache_miss`, a
 * {@link TimeoutError} (or a `DOMException` named `TimeoutError`) a retryable
 * `network` error. An abort of the call's signal propagates unwrapped, as
 * does a FizzyError the executor chose to throw. Anything else is the app's
 * own error and reaches the caller as it was thrown: the same instance, a
 * thrown non-Error value included, never wrapped as `network`.
 */
export function mapExecutorError(error: unknown, signal: AbortSignal | undefined): unknown {
  if (signal?.aborted) return error;
  if (error instanceof FizzyError) return error;
  if (error instanceof CacheMissError) {
    return new FizzyError("cache_miss", error.message, {
      retryable: false,
      hint: "Nothing is cached for this request; read it without only-if-cached to fetch it.",
      cause: error,
    });
  }
  if (error instanceof TimeoutError || (error instanceof DOMException && error.name === "TimeoutError")) {
    return Errors.network("The request executor timed out", error);
  }
  return error;
}

const NATURALLY_IDEMPOTENT = new Set(["GET", "HEAD", "OPTIONS", "PUT", "DELETE"]);

/**
 * The idempotent method set, or an operation its metadata declares naturally
 * idempotent, whatever its method (a PATCH such as UpdateBoard included): the
 * default stack retries those on their declared policy, so the default
 * executor must too.
 */
export function isIdempotent(method: string, operation: string): boolean {
  if (NATURALLY_IDEMPOTENT.has(method.toUpperCase())) return true;
  return metadata.operations[operation]?.idempotent?.natural === true;
}

/** Clients built on an app executor. */
const executorClients = new WeakSet<object>();

/** Marks `client` (the raw openapi-fetch client) as built on an executor. */
export function markExecutorClient(client: object): void {
  executorClients.add(client);
}

/** Whether `client` was built on an executor (its requests carry their operation). */
export function usesExecutor(client: object): boolean {
  return executorClients.has(client);
}

/**
 * Marks an {@link ExecutorRequest} as a download's hop 1 (services/download.ts,
 * README "Downloads"). An enumerable symbol property, so a wrapper that
 * passes on `{ ...request }` keeps it. {@link defaultExecutor} sends such a
 * request as the SDK's own stack sends hop 1: following no redirect (its
 * target is hop 2, which the SDK fetches without credentials), with no cache
 * directive, and bounded by its timeout only until a 2xx's headers have come.
 */
export const DOWNLOAD_HOP: unique symbol = Symbol.for("@37signals/fizzy.downloadHop");

/** Whether `request` is a download's hop 1 (see {@link DOWNLOAD_HOP}). */
export function isDownloadHop(request: ExecutorRequest): boolean {
  return (request as unknown as Record<symbol, unknown>)[DOWNLOAD_HOP] === true;
}

/** A timeout signal that can be called off, and that keeps no process alive. */
function clearableTimeout(ms: number): { signal: AbortSignal; clear: () => void } {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(new DOMException("The operation timed out.", "TimeoutError")), ms);
  (timer as { unref?: () => void }).unref?.();
  return { signal: controller.signal, clear: () => clearTimeout(timer) };
}

// =============================================================================
// The default executor
// =============================================================================

/** Options for {@link defaultExecutor}: the client's own stack, as an executor. */
export interface DefaultExecutorOptions {
  /** Bearer access token or async function that returns one. */
  accessToken?: string | (() => Promise<string>);
  /** Authentication strategy (alternative to accessToken). */
  auth?: AuthStrategy;
  /** Retry an idempotent request on its operation's retry statuses (defaults to true). */
  enableRetry?: boolean;
  /** Each request's time budget across its attempts, in milliseconds (defaults to 30000). */
  requestTimeoutMs?: number;
  /**
   * The transport beneath it. Defaults to `globalThis.fetch`, resolved per
   * request. Either way redirects stay the SDK's: a hop is followed only
   * while it stays on `baseUrl`'s origin.
   */
  fetch?: (request: Request) => Promise<Response>;
  /**
   * The API base URL the client is configured with (defaults to
   * `https://app.fizzy.do`). A request to another origin is refused, with
   * `usage`, before it is authenticated or sent; a request to localhost is
   * allowed whatever the base URL, for development. That latitude is
   * localhost's alone: a listed `developmentHttpHosts` host gets none.
   */
  baseUrl?: string;
  /**
   * Hosts whose `baseUrl` may use plain `http://`, as for the client's
   * `developmentHttpHosts`: exact, case-insensitive bare hosts, any port,
   * refused with `usage` when malformed. Set it only in development builds.
   * It exempts them from HTTPS only: a request off `baseUrl`'s origin is
   * still refused, to a listed host too.
   */
  developmentHttpHosts?: readonly string[];
}

const DEFAULT_BASE_URL = "https://app.fizzy.do";

/** A URL's origin, for an error message: never its path or query. */
function originOf(url: string): string {
  try {
    return new URL(url).origin;
  } catch {
    return "an unparseable URL";
  }
}

/** Whether a URL names a username or password (an unparsable one names neither). */
function carriesUserinfo(url: string): boolean {
  try {
    const parsed = new URL(url);
    return parsed.username !== "" || parsed.password !== "";
  } catch {
    return false;
  }
}

/**
 * A URL on localhost, allowed whatever the base URL, for development (as
 * basecamp-sdk). A listed development host is not: it is exempt from HTTPS
 * only, so a request to one must be on the base URL's origin.
 */
function isLocalhostUrl(url: string): boolean {
  try {
    return isLocalhost(new URL(url).hostname);
  } catch {
    return false;
  }
}

/** An error's name or a transport's code, when it is a plain identifier (TypeError, ECONNREFUSED). */
const IDENTIFIER = /^[A-Za-z_$][A-Za-z0-9_$]{0,63}$/;

/** The first identifier-shaped `code` on `error` or its causes (undici puts it on the cause). */
function transportCode(error: unknown): string | undefined {
  let current = error;
  for (let depth = 0; depth < 5 && current !== null && typeof current === "object"; depth++) {
    const code = (current as { code?: unknown }).code;
    if (typeof code === "string" && IDENTIFIER.test(code)) return code;
    current = (current as { cause?: unknown }).cause;
  }
  return undefined;
}

/**
 * A transport's failure to send, as the SDK's `network` error. Its message,
 * cause chain and properties can quote the request's URL, whose path and
 * query can be signed, so none of its text is kept (as fizzy #268/#269 keep a
 * refused credential out): only its kind (an Error's name) and the code a
 * transport put on it, each only when it is a plain identifier. The cause is
 * a fresh Error carrying the same, never the original.
 */
function sendFailure(error: unknown): FizzyError {
  const kind = error instanceof Error
    ? (IDENTIFIER.test(error.name) ? error.name : "Error")
    : `a thrown ${error === null ? "null" : typeof error}`;
  const code = transportCode(error);
  const detail = code ? `${kind}, ${code}` : kind;
  const cause = new Error(`The transport failed to send the request (${detail}); its message is withheld, as it can quote the request's URL`);
  if (error instanceof Error) cause.name = kind;
  return Errors.network(`The request executor failed to send the request (${detail})`, cause);
}

/** The headers the auth strategy owns: a request's own value never replaces them. */
const CREDENTIAL_HEADERS = new Set(["authorization", "cookie"]);

/** Something the app's own code threw while an attempt was prepared (its auth strategy, its configure). */
class AppThrow {
  constructor(readonly reason: unknown) {}
}

/** Opens one attempt's body: the request init, whether it streams, and the progress report for bytes and Blobs. */
function openBody(body: ExecutorRequestBody): {
  init: Uint8Array | Blob | ReadableStream<Uint8Array>;
  stream: boolean;
  whole?: () => void;
} {
  const { source, onProgress } = body;
  if (typeof source === "function") {
    const stream = source();
    if (!onProgress) return { init: stream, stream: true };
    let sent = 0;
    const counted = stream.pipeThrough(
      new TransformStream<Uint8Array, Uint8Array>({
        transform(chunk, controller) {
          sent += chunk.byteLength;
          controller.enqueue(chunk);
          try { onProgress(sent, body.length); } catch { /* progress must not interrupt */ }
        },
      }),
    );
    return { init: counted, stream: true };
  }
  const total = source instanceof Blob ? source.size : source.byteLength;
  return {
    init: source,
    stream: false,
    whole: onProgress ? () => { try { onProgress(total, total); } catch { /* progress must not interrupt */ } } : undefined,
  };
}

/**
 * The SDK's own stack as a {@link RequestExecutor}: refuses a request off
 * `baseUrl`'s origin before any credential is applied; authenticates every
 * attempt; retries an idempotent request on its operation's retry statuses
 * (honouring a 429's `Retry-After`), never an `only-if-cached` 504; applies
 * the call's `configure`; opens a stream body once per attempt; and sends
 * through the transport under the SDK's redirect policy. It sends the
 * request's headers as given, over any same-named header the auth strategy
 * set (Authorization and Cookie excepted, which stay the strategy's): they
 * already carry the call's headers, and a wrapper's change to them stands. A
 * request marked {@link ExecutorRequest.skipAuth} is sent without the auth
 * strategy, with its own Cookie as given and no Authorization.
 *
 * A request that outlives `requestTimeoutMs` rejects with
 * {@link TimeoutError}, and a failure to send with the SDK's `network` error
 * naming only the failure's kind and code: no text of the transport's, whose
 * message can quote the signed URL, in its message, its cause or what the
 * hooks see. What the auth strategy or `configure` throws is the app's
 * own and rejects as thrown. It holds no ETag cache, so it never marks a
 * response with {@link markNotModified}, and fires no hooks of its own: a
 * client built on any executor fires request hooks once per execute.
 *
 * @example
 * ```ts
 * const sdk = defaultExecutor({ accessToken });
 * const client = createFizzyClient({
 *   accountId,
 *   executor: (request) => {
 *     log(request.operation.operation);
 *     return sdk(request);
 *   },
 * });
 * ```
 */
export function defaultExecutor(options: DefaultExecutorOptions = {}): RequestExecutor {
  const { accessToken, auth, enableRetry = true, requestTimeoutMs = 30000 } = options;
  if (auth && accessToken) {
    throw new FizzyError("usage", "Provide either 'auth' or 'accessToken', not both");
  }
  if (!auth && !accessToken) {
    throw new FizzyError("usage", "Either 'auth' or 'accessToken' is required");
  }
  if (options.fetch !== undefined && typeof options.fetch !== "function") {
    throw new FizzyError("usage", "'fetch' must be a function taking a Request");
  }
  const authStrategy: AuthStrategy = auth ?? bearerAuth(accessToken!);
  const baseUrl = options.baseUrl ?? DEFAULT_BASE_URL;
  const apiOrigin = assertCredentialBaseUrl(baseUrl, normalizeDevelopmentHttpHosts(options.developmentHttpHosts));
  const transport = options.fetch ?? ((request: Request) => globalThis.fetch(request));

  const execute = async (request: ExecutorRequest): Promise<Response> => {
    // A URL carrying userinfo is refused before the auth strategy runs or a
    // Request is built: the platform's own refusal quotes the whole URL, its
    // password and query with it. The message names the origin only.
    if (carriesUserinfo(request.url)) {
      throw new FizzyError(
        "usage",
        `Refusing a request URL that carries credentials (userinfo) for ${originOf(request.url)}`,
        { hint: "A request executor may not add a username or password to the URL; credentials come from the auth strategy." },
      );
    }
    if (originOf(request.url) !== apiOrigin && !isLocalhostUrl(request.url)) {
      throw new FizzyError(
        "usage",
        `Refusing to send credentials to a different origin than the configured base URL: ${originOf(request.url)}`,
        { hint: "A request executor may not move a request off the API origin; pass defaultExecutor({ baseUrl }) to name it." },
      );
    }
    // A hand-built request may lack the policy; fall back to the metadata.
    const policy = request.retryPolicy ?? retryPolicyFor(request.operation.operation, request.idempotent);
    const declared: RetryConfig = {
      ...policy,
      retryOn: [...policy.retryOn],
      maxAttempts: request.idempotent ? policy.maxAttempts : 1,
    };
    const maxAttempts = enableRetry ? declared.maxAttempts : 1;
    const body = request.body;
    const skipAuth = request.skipAuth === true;
    // A download's hop 1 is bounded until its answer's headers have come: a
    // 2xx's body is the file, the caller's to read for as long as it takes.
    // Each of its attempts gets its own deadline, as on the client's own
    // stack, and only the caller's cancel cuts a wait between them; any other
    // request's deadline spans its retries.
    const downloadHop = isDownloadHop(request);
    let deadline: ReturnType<typeof clearableTimeout> | undefined;
    let timeout!: AbortSignal;
    let signal!: AbortSignal;
    const arm = () => {
      deadline = downloadHop ? clearableTimeout(requestTimeoutMs) : undefined;
      timeout = deadline?.signal ?? AbortSignal.timeout(requestTimeoutMs);
      // Every call has a signal now (a raw call's comes from its native
      // Request), so this runs on every send. AbortSignal.any where the
      // runtime has it: it holds the caller's signal weakly, where a listener
      // would stay on a reused signal after the send. Node 20.0 to 20.2 lack
      // it, and get eitherAborts.
      signal = request.signal
        ? typeof AbortSignal.any === "function"
          ? AbortSignal.any([request.signal, timeout])
          : eitherAborts(request.signal, timeout)
        : timeout;
    };
    arm();
    const waitSignal = () => (downloadHop ? request.signal : signal);
    const rearm = () => {
      if (!downloadHop) return;
      deadline?.clear();
      arm();
    };

    const attempt = async (): Promise<Response> => {
      const headers = new Headers(request.headers);
      if (body && !headers.has("Content-Type")) headers.set("Content-Type", body.contentType);
      let built: Request;
      let opened: ReturnType<typeof openBody> | undefined;
      try {
        // A skipAuth request (MagicLinkFlow's sign-in) runs no auth strategy:
        // its only credential is its own Cookie, sent as given. Authorization
        // never comes from a request.
        if (skipAuth) headers.delete("Authorization");
        else await authenticate(authStrategy, headers);
        // The request's own headers (the caller's, or a wrapper's replacement)
        // win over a same-named one the strategy set, as on the default stack,
        // where the caller's are applied after auth (SPEC §13 "Order on each
        // request"). The credential headers stay the strategy's.
        request.headers.forEach((value, name) => {
          if (!CREDENTIAL_HEADERS.has(name) || (skipAuth && name === "cookie")) headers.set(name, value);
        });
        // A GET handed here without its policy's directive (hand-built, or a
        // wrapper that changed the policy and dropped the header) still asks
        // for it, as this executor keeps no store to answer locally: a 504 to
        // only-if-cached is then cache_miss. A Cache-Control the request
        // carries wins (basecamp-sdk SPEC §13 "No SDK store").
        const policyDirective = directive(policyOf(request.requestOptions));
        if (!downloadHop && policyDirective && request.method.toUpperCase() === "GET" && !request.headers.has("Cache-Control")) {
          headers.set("Cache-Control", policyDirective);
        }
        opened = body ? openBody(body) : undefined;
        built = new Request(request.url, {
          method: request.method,
          headers,
          body: opened?.init ?? null,
          signal,
          ...(opened?.stream ? { duplex: "half" } : {}),
          // A download's hop 1 follows no redirect: the SDK reads its target.
          ...(downloadHop ? { redirect: "manual" } : {}),
        } as RequestInit);
        bindRequestOptions(built, request.requestOptions);
      } catch (error) {
        throw new AppThrow(error);
      }
      // The request's headers are the complete set (the call's included, as
      // the app may have changed them): only configure runs, on each hop,
      // redirect hops included, so it sees each hop's own URL; each next hop
      // is rebuilt from the unconfigured one (redirect.ts). A throw from it is
      // the app's own, as from the auth strategy. The response is marked from
      // the headers the last hop sent.
      let sent = built.headers;
      // A download's hop 1 goes to the transport once, as built: its redirect
      // is the SDK's to read, never followed here, on the origin or off it.
      const answered = downloadHop ? await transport(built) : await fetchOnOrigin(apiOrigin, built, transport as typeof fetch, (hop) => {
        try {
          const configured = applyConfigure(hop, requestOptionsFor(hop));
          sent = configured.headers;
          return configured;
        } catch (error) {
          throw new AppThrow(error);
        }
      });
      const response = noteCacheDirective(sent, answered);
      opened?.whole?.();
      return response;
    };

    try {
      for (let tries = 0; ; tries++) {
        let response: Response;
        try {
          response = await attempt();
        } catch (error) {
          // A download's hop 1 is resent on a failure to send, as on the
          // client's own stack; never past a cancel, the deadline, the app's
          // own throw, or the SDK's final refusal.
          const final = !downloadHop || error instanceof AppThrow || signal.aborted || tries >= maxAttempts - 1;
          if (final || (error instanceof FizzyError && !error.retryable)) throw error;
          deadline?.clear();
          await sleepUnlessAborted(calculateBackoffDelay(declared, tries), waitSignal());
          rearm();
          continue;
        }
        if (
          !declared.retryOn.includes(response.status) ||
          isOnlyIfCachedMiss(response) ||
          tries >= maxAttempts - 1
        ) {
          // A download's file outlives the deadline; any other answer's body
          // is read under it (an error's, by the download), and the timer is
          // unref'd, so it lapses harmlessly once that read is done.
          if (response.status >= 200 && response.status < 300) deadline?.clear();
          return response;
        }
        const delay = downloadHop
          ? (downloadRetryAfterMs(response) ?? calculateBackoffDelay(declared, tries))
          : retryDelay(response, declared, tries);
        // Not awaited: a tee branch's cancel settles only once the other
        // branch is done (see redirect.ts).
        void response.body?.cancel().catch(() => {});
        if (downloadHop) deadline?.clear();
        await sleepUnlessAborted(delay, waitSignal());
        rearm();
      }
    } catch (error) {
      deadline?.clear();
      // What the app's own code threw while preparing an attempt (its auth
      // strategy, its configure) is the app's, and leaves as thrown; a client
      // reads it as any executor's throw.
      if (error instanceof AppThrow) {
        if (timeout.aborted && !request.signal?.aborted && error.reason === timeout.reason) throw new TimeoutError();
        throw error.reason;
      }
      if (timeout.aborted && !request.signal?.aborted) throw new TimeoutError();
      // The caller's cancellation, the SDK's own errors (a refused redirect)
      // and the typed outcomes a custom fetch beneath may throw pass as they
      // are; any other failure to send is `network`, projected (sendFailure).
      if (request.signal?.aborted || error instanceof FizzyError) throw error;
      if (error instanceof CacheMissError || error instanceof TimeoutError) throw error;
      if (error instanceof DOMException && (error.name === "AbortError" || error.name === "TimeoutError")) throw error;
      throw sendFailure(error);
    }
  };
  // A stream body is reported per chunk as the platform pulls it; bytes or a
  // Blob once, whole, when the response arrives.
  return Object.assign(execute, { supportsUploadProgress: true });
}
