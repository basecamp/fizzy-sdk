/**
 * `UploadsService.download`: a file Fizzy serves behind an authenticated URL, in
 * one call (README "Downloads").
 *
 * A hand-written composite (AGENTS.md Hard Rule 1), ported from Go's
 * download.go. It constructs no path: the URL arrives whole (a rich-text
 * attachment's `url`, an export's `download_url`), and Active Storage's blob
 * routes are Rails', not the API's, so there is no operation to generate.
 *
 * - Hop 1 is the API: one GET with the client's credentials and User-Agent and
 *   nothing else, on the client's transport (its `fetch` option) or its
 *   executor, following no redirect. It is never routed through openapi-fetch,
 *   the ETag store or redirect.ts: those add JSON headers, a cache, and follow
 *   a same-origin redirect (the Disk service's) with the credential on.
 * - Hop 2 is the storage service: one GET to the redirect's target on the
 *   platform fetch the upload's PUT uses (storage-stall.ts), with the
 *   User-Agent alone, watched wherever no bytes move.
 *
 * Nothing it raises, and nothing the request hooks see, renders more of
 * either URL than its origin: the blob URL names a signed id, and hop 2's
 * target is a signed capability.
 */

import { Errors, FizzyError, errorFromResponse } from "../errors.js";
import type { FizzyHooks, RequestInfo, RequestResult } from "../hooks.js";
import {
  DOWNLOAD_HOP,
  mapExecutorError,
  type ExecutorRequest,
  type RequestExecutor,
  type RetryPolicy,
} from "../executor.js";
import { DEFAULT_RETRY_CONFIG, calculateBackoffDelay, sleepUnlessAborted } from "../retry.js";
import {
  STORAGE_STALL_TIMEOUT_MS,
  StallWatchdog,
  isPlatformTimeout,
  storageRoute,
  watchedDispatcher,
} from "./storage-stall.js";

/** A downloaded file. Read `body` to its end, or cancel it, when done. */
export interface DownloadResult {
  /** The file's bytes, streamed. Read it to its end or `cancel()` it: until then the connection stays open. */
  body: ReadableStream<Uint8Array>;
  /** The answer's Content-Type, `""` when it named none. */
  contentType: string;
  /**
   * The answer's Content-Length, -1 when unknown: none was sent, or the
   * answer was content-encoded (the platform decodes it, so the body's length
   * isn't the header's).
   */
  contentLength: number;
  /** The last segment of the URL's path, percent-decoded, or `"download"` when it has none. */
  filename: string;
}

/** Options for {@link UploadsService.download}. */
export interface DownloadOptions {
  /** Cancels the download: either hop, or a read of the body. A read then rejects with its reason. */
  signal?: AbortSignal;
}

/**
 * What hop 1 needs from the client that built the service: createFizzyClient
 * sets it beside the storage-hop settings. A service built over a bare
 * openapi-fetch client has none, and refuses a download as `usage`.
 */
export interface DownloadHopSettings {
  /** The client's base URL: hop 1 goes to its origin. */
  baseUrl: string;
  /** The client's `requestTimeoutMs`: hop 1's bound until its answer's headers have come. */
  requestTimeoutMs: number;
  /** The client's hooks: they see hop 1, at its origin, and never hop 2. */
  hooks?: FizzyHooks;
  /** Writes the client's credentials onto hop 1's headers (its auth strategy); absent under an executor. */
  authenticate?: (headers: Headers) => Promise<void>;
  /** The client's transport (its `fetch` option, else the global fetch, resolved per request); absent under an executor. */
  transport?: (request: Request) => Promise<Response>;
  /** The client's app executor, which hop 1 is handed to exactly once. */
  executor?: RequestExecutor;
}

/** What the download reads from the client's storage-hop settings (uploads-extensions.ts). */
export interface DownloadSettings {
  userAgent: string;
  enableRetry: boolean;
  allowsPlainHttp: (url: URL) => boolean;
  retryBaseDelayMs?: number;
  stallTimeoutMs?: number;
  download?: DownloadHopSettings;
}

/** The statuses hop 1 is resent on, besides a network error. A 500 is not among them. */
const RESEND_ON: readonly number[] = Object.freeze([429, 502, 503, 504]);

/** The redirects hop 1 dispatches on and hop 2 refuses. */
const REDIRECT_STATUSES: ReadonlySet<number> = new Set([301, 302, 303, 307, 308]);

/** The operation an executor and the hooks are told hop 1 is. */
const DOWNLOAD_OPERATION = Object.freeze({
  service: "Uploads",
  operation: "UploadsDownload",
  resourceType: "upload",
  isMutation: false,
});

function usage(message: string, hint?: string): FizzyError {
  return new FizzyError("usage", message, hint ? { hint } : undefined);
}

/**
 * The download, both hops. `serverRuntime` is whether the platform fetch
 * sends a User-Agent and hands back a redirect's Location (Node, Bun, Deno),
 * which a browser does neither of.
 */
export async function download(
  rawUrl: string,
  settings: DownloadSettings,
  serverRuntime: boolean,
  options: DownloadOptions = {},
): Promise<DownloadResult> {
  const signal = options.signal;
  if (signal?.aborted) throw signal.reason;
  const hop = settings.download;
  if (!hop) {
    throw usage("uploads.download needs a client from createFizzyClient: it sends hop 1 with that client's credentials");
  }
  const apiOrigin = new URL(hop.baseUrl).origin;
  const target = downloadURL(rawUrl, apiOrigin);
  const filename = filenameFromURL(target);

  const { response, release, detach } = await requestDownloadHop(target, settings, hop, signal);
  try {
    if (response.type === "opaqueredirect") {
      // A browser's manual redirect hides its Location.
      throw usage(
        "uploads.download needs a server runtime (Node, Bun or Deno): this platform hides where the download's redirect leads",
        "In a browser, fetch's manual redirect is opaque, so hop 2's URL can't be read. Download on a server, or link the user to the file.",
      );
    }
    const status = response.status;
    if (REDIRECT_STATUSES.has(status)) {
      void response.body?.cancel().catch(() => {});
      release();
      const location = downloadLocation(target, response, apiOrigin, settings.allowsPlainHttp);
      return await fetchSignedDownload(location, filename, settings, serverRuntime, signal);
    }
    if (status >= 200 && status < 300) {
      release();
      return {
        body: endingWith(response.body, detach),
        contentType: response.headers.get("Content-Type") ?? "",
        contentLength: contentLengthOf(response),
        filename,
      };
    }
    throw await downloadStatusError(response);
  } finally {
    release();
  }
}

/**
 * The URL hop 1 requests: `rawUrl` on the API's origin. A path beginning
 * with a single "/" keeps its path and query; an absolute http or https URL
 * has its origin replaced, keeping its path and query. The fragment is
 * dropped. Anything else is `usage`, before any request.
 *
 * WHATWG URL parsing is laxer than the contract: it reads a backslash as a
 * slash, strips tabs and newlines, and finds a host in `https:///x` or
 * `https:/x`. So the shape is checked on the raw string first, and the
 * result's origin is checked again before anything is sent.
 */
export function downloadURL(rawUrl: string, apiOrigin: string): URL {
  if (typeof rawUrl !== "string" || rawUrl === "") throw usage("download URL is required");
  const refused = () => usage("download URL must be a path or an absolute http or https URL");
  // Control characters and backslashes: never in a URL the API hands out, and
  // each can turn a path into another host under WHATWG parsing.
  if (/[\u0000-\u001F\u007F\\]/.test(rawUrl)) throw refused();
  let parsed: URL;
  try {
    if (rawUrl.startsWith("/")) {
      if (rawUrl.startsWith("//")) throw refused();
      parsed = new URL(rawUrl, apiOrigin);
    } else if (/^https?:\/\/[^/?#@]/i.test(rawUrl)) {
      parsed = new URL(rawUrl);
      if (parsed.host === "") throw refused();
    } else {
      throw refused();
    }
  } catch (error) {
    if (error instanceof FizzyError) throw error;
    // Never chained: the parser's error quotes its input.
    throw usage("download URL does not parse");
  }
  // Built on the API's origin, the path set as a path: a path of "//x" stays a
  // path, where new URL("//x", origin) would name the host x.
  const rewritten = new URL(apiOrigin);
  rewritten.pathname = parsed.pathname;
  rewritten.search = parsed.search;
  if (rewritten.origin !== apiOrigin || rewritten.username !== "" || rewritten.password !== "") throw refused();
  return rewritten;
}

/**
 * The last non-empty segment of `url`'s path as sent, percent-decoded once, or "download" when
 * there is none or it would name a directory: empty, ".", "..", or holding a slash or
 * backslash once decoded.
 */
export function filenameFromURL(url: URL): string {
  const path = url.pathname.replace(/\/+$/, "");
  const segment = path.slice(path.lastIndexOf("/") + 1);
  let name = segment;
  try {
    name = decodeURIComponent(segment);
  } catch {
    name = segment;
  }
  return name === "" || name === "." || name === ".." || /[\\/]/.test(name) ? "download" : name;
}

/** Hop 1's answer, and the release of its bound: called once the answer has been dealt with. */
interface HopAnswer {
  response: Response;
  release: () => void;
  /** Takes hop 1's listener off the caller's signal: called once a 2xx's body ends, fails or is cancelled. */
  detach: () => void;
}

/** Calls each hook, never letting one interrupt the download. */
function callHook(fn: () => void): void {
  try {
    fn();
  } catch {
    // Hooks must not interrupt.
  }
}

function hookResult(startTime: number, statusCode: number, error?: unknown): RequestResult {
  return {
    statusCode,
    durationMs: Math.round(performance.now() - startTime),
    fromCache: false,
    ...(error !== undefined ? { error: error instanceof Error ? error : new Error("The download request failed") } : {}),
  };
}

/** Hop 1's retry policy: the client's attempts and backoff, on 429, 502, 503 and 504 only. */
function downloadRetryPolicy(settings: DownloadSettings): RetryPolicy {
  return Object.freeze({
    maxAttempts: settings.enableRetry ? DEFAULT_RETRY_CONFIG.maxAttempts : 1,
    retryOn: RESEND_ON,
    baseDelayMs: settings.retryBaseDelayMs ?? DEFAULT_RETRY_CONFIG.baseDelayMs,
    backoff: DEFAULT_RETRY_CONFIG.backoff,
  });
}

/**
 * Sends hop 1 and returns its final answer: a redirect, a 2xx, or a status no
 * resend changed. Under an executor it is one execute, whatever it answers.
 */
async function requestDownloadHop(
  target: URL,
  settings: DownloadSettings,
  hop: DownloadHopSettings,
  signal: AbortSignal | undefined,
): Promise<HopAnswer> {
  const origin = target.origin;
  const hooks = hop.hooks;
  const policy = downloadRetryPolicy(settings);
  if (hop.executor) {
    return { response: await executeDownloadHop(hop.executor, target, settings, hooks, policy, signal), release: () => {}, detach: () => {} };
  }
  if (!hop.authenticate || !hop.transport) {
    throw usage("uploads.download needs a client from createFizzyClient: it sends hop 1 with that client's credentials");
  }
  const backoff = { ...DEFAULT_RETRY_CONFIG, baseDelayMs: policy.baseDelayMs };

  for (let attempt = 1; ; attempt++) {
    const info: RequestInfo = { method: "GET", url: origin, attempt };
    const headers = new Headers();
    await hop.authenticate(headers);
    // The SDK's own header goes on after the strategy's, which are the credentials.
    headers.set("User-Agent", settings.userAgent);

    // The client's timeout bounds hop 1 until its answer's headers have come,
    // and for anything but a 2xx until its body has been dealt with.
    const controller = new AbortController();
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      controller.abort(new DOMException("The download request timed out", "TimeoutError"));
    }, hop.requestTimeoutMs);
    const onAbort = () => controller.abort(signal!.reason);
    if (signal) {
      if (signal.aborted) controller.abort(signal.reason);
      else signal.addEventListener("abort", onAbort, { once: true });
    }
    const request = new Request(target.href, { method: "GET", headers, redirect: "manual", signal: controller.signal });

    const startTime = performance.now();
    callHook(() => hooks?.onRequestStart?.(info));
    let response: Response;
    let failure: FizzyError;
    let retryAfter: number | undefined;
    try {
      response = await hop.transport(request);
    } catch (error) {
      clearTimeout(timer);
      signal?.removeEventListener("abort", onAbort);
      if (signal?.aborted) {
        callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, 0, signal.reason)));
        throw signal.reason;
      }
      if (error instanceof FizzyError && !error.retryable) {
        // The SDK's own refusal, or a transport's, is final.
        callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, 0, error)));
        throw error;
      }
      failure = timedOut
        ? new FizzyError("network", `The download request to ${origin} timed out`, {
            retryable: true,
            hint: "Check your network connection",
          })
        : error instanceof FizzyError
          ? error
          : Errors.network(`The download request to ${origin} failed`, withheldCause(error));
      callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, 0, failure)));
      if (attempt >= policy.maxAttempts) throw failure;
      const delay = calculateBackoffDelay(backoff, attempt - 1);
      callHook(() => hooks?.onRetry?.(info, attempt + 1, failure, delay));
      await sleepUnlessAborted(delay, signal);
      continue;
    }
    callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, response.status)));
    let released = false;
    const ok = response.status >= 200 && response.status < 300;
    const release = () => {
      if (released) return;
      released = true;
      clearTimeout(timer);
      // A 2xx's body is the file: the caller's signal still cancels its reads.
      if (!ok) signal?.removeEventListener("abort", onAbort);
    };
    if (ok) release();
    if (!RESEND_ON.includes(response.status)) {
      return { response, release, detach: () => signal?.removeEventListener("abort", onAbort) };
    }

    try {
      retryAfter = retryAfterMs(response);
      failure = await downloadStatusError(response);
    } catch (error) {
      release();
      if (signal?.aborted) throw signal.reason;
      throw timedOut
        ? new FizzyError("network", `The download request to ${origin} timed out`, { retryable: true, hint: "Check your network connection" })
        : Errors.network(`The download request to ${origin} failed`, withheldCause(error));
    } finally {
      release();
    }
    if (attempt >= policy.maxAttempts) throw failure;
    const delay = retryAfter ?? calculateBackoffDelay(backoff, attempt - 1);
    callHook(() => hooks?.onRetry?.(info, attempt + 1, failure, delay));
    await sleepUnlessAborted(delay, signal);
  }
}

/**
 * Hop 1 under an app executor: one execute, its answer whatever it is. An
 * executor that followed the redirect has fetched the file. The policy it is
 * handed resends nothing on a 500.
 */
async function executeDownloadHop(
  executor: RequestExecutor,
  target: URL,
  settings: DownloadSettings,
  hooks: FizzyHooks | undefined,
  policy: RetryPolicy,
  signal: AbortSignal | undefined,
): Promise<Response> {
  const request: ExecutorRequest = {
    operation: { ...DOWNLOAD_OPERATION },
    method: "GET",
    url: target.href,
    // The User-Agent alone: no JSON headers, no cache directive, no caller headers.
    headers: new Headers({ "User-Agent": settings.userAgent }),
    body: null,
    idempotent: true,
    skipAuth: false,
    retryPolicy: policy,
    requestOptions: Object.freeze(signal ? { signal } : {}),
    signal,
  };
  // Enumerable, so a wrapper's { ...request } keeps it (executor.ts).
  Object.defineProperty(request, DOWNLOAD_HOP, { value: true, enumerable: true });

  const info: RequestInfo = { method: "GET", url: target.origin, attempt: 1 };
  const startTime = performance.now();
  callHook(() => hooks?.onRequestStart?.(info));
  let response: unknown;
  try {
    response = await executor(request);
    if (!(response instanceof Response)) {
      const defect = new TypeError("the request executor resolved to something other than a Response");
      throw Errors.network(`The request executor failed to send the request: ${defect.message}`, defect);
    }
    const status = response.status;
    if (!Number.isInteger(status) || status < 200 || status > 599) {
      throw new FizzyError(
        "usage",
        `The request executor returned status ${status}; an executor returns a final status, an integer from 200 to 599`,
      );
    }
  } catch (error) {
    callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, 0, error)));
    throw mapExecutorError(error, signal);
  }
  callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, response.status)));
  return response;
}

/**
 * Maps a hop-1 status that is neither a redirect nor a 2xx, as for any
 * request. A 500 is not retryable here: hop 1 never resends one.
 */
async function downloadStatusError(response: Response): Promise<FizzyError> {
  const mapped = await errorFromResponse(response, response.headers.get("X-Request-Id") ?? undefined);
  if (mapped.httpStatus !== 500 || !mapped.retryable) return mapped;
  return new FizzyError(mapped.code, mapped.message, {
    httpStatus: mapped.httpStatus,
    retryable: false,
    ...(mapped.hint !== undefined ? { hint: mapped.hint } : {}),
    ...(mapped.requestId !== undefined ? { requestId: mapped.requestId } : {}),
  });
}

/** The wait a resent answer asks for: its Retry-After, in seconds or as a date, at any resent status. */
function retryAfterMs(response: Response): number | undefined {
  const value = response.headers.get("Retry-After");
  if (value === null) return undefined;
  const trimmed = value.trim();
  if (/^\d+$/.test(trimmed)) return Number(trimmed) * 1000;
  const date = Date.parse(trimmed);
  return Number.isNaN(date) ? undefined : Math.max(0, date - Date.now());
}

/**
 * Hop 1's redirect target, resolved against the URL it answered, or why it
 * isn't followed. None of the Location is rendered: it is signed.
 */
function downloadLocation(
  target: URL,
  response: Response,
  apiOrigin: string,
  allowsPlainHttp: (url: URL) => boolean,
): URL {
  const status = response.status;
  const requestId = response.headers.get("X-Request-Id") ?? undefined;
  const location = response.headers.get("Location");
  const refused = (why: string) =>
    Errors.apiError(`The download's redirect (HTTP ${status}) ${why}; not followed`, status, requestId ? { requestId } : undefined);
  if (location === null || location === "") throw refused("has no Location");
  let url: URL;
  try {
    url = new URL(location, target);
  } catch {
    throw refused("names a Location that does not parse");
  }
  url.hash = "";
  if (url.username !== "" || url.password !== "") throw refused("names a Location carrying a username or password");
  if (url.origin === apiOrigin && isSignInPath(url.pathname)) {
    // Fizzy answers a request it can't authenticate (a lapsed cookie
    // session) by redirecting to sign in.
    throw new FizzyError("auth_required", "Authentication failed", {
      httpStatus: status,
      ...(requestId ? { requestId } : {}),
      hint: "Fizzy redirected the download to sign in: the session has expired or the credential isn't accepted",
    });
  }
  if (url.host !== "" && (url.protocol === "https:" || (url.protocol === "http:" && allowsPlainHttp(url)))) return url;
  throw refused("does not name an https URL");
}

/** Fizzy's sign-in: /session, /session/new, /session/menu and the like. */
function isSignInPath(path: string): boolean {
  return path === "/session" || path.startsWith("/session/");
}

/** The answer's Content-Length, -1 when it named none or the body is decoded from a content coding. */
function contentLengthOf(response: Response): number {
  const encoding = response.headers.get("Content-Encoding");
  if (encoding !== null && encoding.trim().toLowerCase() !== "identity") return -1;
  const value = response.headers.get("Content-Length")?.trim();
  return value !== undefined && /^\d+$/.test(value) ? Number(value) : -1;
}

/** `source` as it reads, calling `done` once when it ends, fails or is cancelled. */
function endingWith(source: ReadableStream<Uint8Array> | null, done: () => void): ReadableStream<Uint8Array> {
  if (!source) {
    done();
    return emptyBody();
  }
  const reader = source.getReader();
  return new ReadableStream<Uint8Array>(
    {
      async pull(controller) {
        let chunk: Awaited<ReturnType<typeof reader.read>>;
        try {
          chunk = await reader.read();
        } catch (error) {
          done();
          controller.error(error);
          return;
        }
        if (chunk.done) {
          done();
          controller.close();
          return;
        }
        controller.enqueue(chunk.value);
      },
      cancel(reason) {
        done();
        return reader.cancel(reason);
      },
    },
    { highWaterMark: 0 },
  );
}

function emptyBody(): ReadableStream<Uint8Array> {
  return new ReadableStream<Uint8Array>({ start: (controller) => controller.close() });
}

/**
 * A fresh cause for a platform failure: its kind and code only. The
 * platform's message, cause chain and properties can quote the URL.
 */
function withheldCause(error: unknown): Error {
  const identifier = /^[A-Za-z_$][A-Za-z0-9_$]{0,63}$/;
  const kind = error instanceof Error && identifier.test(error.name) ? error.name : "Error";
  let code: string | undefined;
  let at: unknown = error;
  for (let depth = 0; depth < 5 && at !== null && typeof at === "object"; depth++) {
    const value = (at as { code?: unknown }).code;
    if (typeof value === "string" && identifier.test(value)) {
      code = value;
      break;
    }
    at = (at as { cause?: unknown }).cause;
  }
  const cause = new Error(`The transport failed (${code ? `${kind}, ${code}` : kind}); its message is withheld, as it can quote the URL`);
  cause.name = kind;
  return cause;
}

/**
 * Hop 2: one GET to the signed target on the platform fetch the upload's PUT
 * uses, with the User-Agent alone: no credentials, no executor, no hooks,
 * never resent, no redirect followed.
 *
 * Watched wherever no bytes move (storage-stall.ts). Where the global fetch
 * is Node's own, through a dispatcher that sees the connection, the request
 * sent and the answer's headers; anywhere else by its signal alone, which
 * can't tell connecting from waiting for the answer, so the whole wait is
 * named the answer's. Once the answer has come, the clock runs only while
 * the caller reads the body.
 */
async function fetchSignedDownload(
  target: URL,
  filename: string,
  settings: DownloadSettings,
  serverRuntime: boolean,
  signal: AbortSignal | undefined,
): Promise<DownloadResult> {
  const origin = target.origin;
  const limit = settings.stallTimeoutMs !== undefined && settings.stallTimeoutMs > 0 ? settings.stallTimeoutMs : STORAGE_STALL_TIMEOUT_MS;
  // The platform fetch, resolved now: never the client's `fetch` or executor.
  const platformFetch = globalThis.fetch;
  const dispatcher = serverRuntime ? storageRoute(platformFetch)?.dispatcher : undefined;
  const watchdog = new StallWatchdog(limit, signal, true);
  if (!dispatcher) watchdog.awaitingAnswer();
  const headers = new Headers();
  // A browser would make it a CORS preflight header.
  if (serverRuntime) headers.set("User-Agent", settings.userAgent);
  const request = new Request(target.href, {
    method: "GET",
    headers,
    // No ambient credential (a browser's cookies on a same-origin Disk URL),
    // and no destination the storage host picks.
    credentials: "omit",
    redirect: "manual",
    signal: watchdog.signal,
  });

  let response: Response;
  try {
    response = await (dispatcher
      ? platformFetch.call(globalThis, request, { dispatcher: watchedDispatcher(dispatcher, watchdog) } as RequestInit)
      : platformFetch.call(globalThis, request));
  } catch (error) {
    watchdog.stop();
    // The caller's abort is the caller's, even one that lands after a stall.
    if (signal?.aborted) throw signal.reason;
    throw downloadNetworkError(watchdog, error, origin);
  }
  watchdog.answered();

  const status = response.status;
  const requestId = response.headers.get("X-Request-Id") ?? undefined;
  if (response.type === "opaqueredirect" || REDIRECT_STATUSES.has(status)) {
    watchdog.stop();
    void response.body?.cancel().catch(() => {});
    throw Errors.apiError(
      status === 0 ? "a redirect on the signed download hop is not followed" : `redirect ${status} on the signed download hop is not followed`,
      status === 0 ? undefined : status,
      { hint: `The storage service at ${origin} redirected the download; it is fetched only from the URL the API named`, ...(requestId ? { requestId } : {}) },
    );
  }
  if (status < 200 || status >= 300) {
    watchdog.stop();
    // Its body is not read: an S3 error document can echo the signed request.
    void response.body?.cancel().catch(() => {});
    throw Errors.apiError(`download failed with status ${status}`, status, {
      hint: `The storage service at ${origin} refused the download`,
      ...(requestId ? { requestId } : {}),
    });
  }
  return {
    body: watchedBody(response.body, watchdog, signal, origin),
    contentType: response.headers.get("Content-Type") ?? "",
    contentLength: contentLengthOf(response),
    filename,
  };
}

/**
 * Hop 2's transport failure: a stall, or a bound of the platform's own, as a
 * retryable network error naming the phase; anything else as a network
 * error. Either names the origin alone.
 */
function downloadNetworkError(watchdog: StallWatchdog, error: unknown, origin: string): FizzyError {
  const timeout = watchdog.stalled ?? (isPlatformTimeout(error) ? watchdog.timeout() : undefined);
  if (timeout) {
    return new FizzyError("network", `The download from ${origin} ${timeout.message}`, {
      retryable: true,
      hint: "Check your network connection",
      cause: timeout,
    });
  }
  return Errors.network(`The download from ${origin} failed in transit`, withheldCause(error));
}

/**
 * Hop 2's body as the caller reads it. A pull happens only when the caller
 * reads (highWaterMark 0), and the watchdog's clock runs only inside one: a
 * byte delivered is progress, and time between reads is the caller's. The
 * end, an error or a cancel ends the watchdog.
 */
function watchedBody(
  source: ReadableStream<Uint8Array> | null,
  watchdog: StallWatchdog,
  signal: AbortSignal | undefined,
  origin: string,
): ReadableStream<Uint8Array> {
  if (!source) {
    watchdog.stop();
    return emptyBody();
  }
  const reader = source.getReader();
  return new ReadableStream<Uint8Array>(
    {
      async pull(controller) {
        watchdog.readStarted();
        let chunk: Awaited<ReturnType<typeof reader.read>>;
        try {
          chunk = await reader.read();
        } catch (error) {
          watchdog.stop();
          controller.error(signal?.aborted ? signal.reason : downloadNetworkError(watchdog, error, origin));
          return;
        }
        if (chunk.done) {
          watchdog.stop();
          controller.close();
          return;
        }
        if (chunk.value.byteLength > 0) watchdog.received();
        watchdog.hold();
        controller.enqueue(chunk.value);
      },
      cancel(reason) {
        watchdog.stop();
        return reader.cancel(reason);
      },
    },
    { highWaterMark: 0 },
  );
}
