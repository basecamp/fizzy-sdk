/**
 * A download's hop 1 (download.ts, README "Downloads"): the request that says
 * it is one, and the one way the SDK's own stack sends it. The client's
 * download and the default executor (executor.ts) both send it here, so
 * wrapping the default executor changes nothing a download does.
 */

import { Errors, FizzyError, errorFromResponse } from "../errors.js";
import type { FizzyHooks, RequestInfo, RequestResult } from "../hooks.js";
import type { ExecutorRequest, RetryPolicy } from "../executor.js";
import { CREDENTIAL_HEADERS } from "../credentials.js";
import { DEFAULT_RETRY_CONFIG, calculateBackoffDelay, downloadRetryAfterMs, sleepUnlessAborted, type RetryConfig } from "../retry.js";

/** The operation an executor and the hooks are told hop 1 is. No spec operation has the name. */
const DOWNLOAD_OPERATION = Object.freeze({
  service: "Uploads",
  operation: "UploadsDownload",
  resourceType: "upload",
  isMutation: false,
});

/** The statuses hop 1 is resent on, besides a network error. A 500 is not among them. */
const RESEND_ON: readonly number[] = Object.freeze([429, 502, 503, 504]);

/**
 * Whether `request` is a download's hop 1, by the operation it names, as
 * basecamp-sdk's is told: a wrapper that rebuilds the request keeps it one.
 */
export function isDownloadHop(request: ExecutorRequest): boolean {
  return request.operation.operation === DOWNLOAD_OPERATION.operation && request.method.toUpperCase() === "GET";
}

/** Hop 1's retry policy: the client's attempts and backoff, on 429, 502, 503 and 504 only. */
function downloadRetryPolicy(enableRetry: boolean, baseDelayMs = DEFAULT_RETRY_CONFIG.baseDelayMs): RetryPolicy {
  return Object.freeze({
    maxAttempts: enableRetry ? DEFAULT_RETRY_CONFIG.maxAttempts : 1,
    retryOn: RESEND_ON,
    baseDelayMs,
    backoff: DEFAULT_RETRY_CONFIG.backoff,
  });
}

/** Hop 1 as the client's own stack sends it and an app executor receives it. */
export function downloadRequest(
  target: URL,
  settings: { userAgent: string; enableRetry: boolean; retryBaseDelayMs?: number },
  signal: AbortSignal | undefined,
): ExecutorRequest {
  return {
    operation: { ...DOWNLOAD_OPERATION },
    method: "GET",
    url: target.href,
    // The User-Agent alone: no JSON headers, no cache directive, no caller headers.
    headers: new Headers({ "User-Agent": settings.userAgent }),
    body: null,
    idempotent: true,
    skipAuth: false,
    retryPolicy: downloadRetryPolicy(settings.enableRetry, settings.retryBaseDelayMs),
    requestOptions: Object.freeze(signal ? { signal } : {}),
    signal,
  };
}

/** What sending hop 1 takes of the stack it is sent on. */
export interface DownloadHopStack {
  /** Writes the credentials onto hop 1's headers. What it throws is the app's, and leaves as thrown. */
  authenticate: (headers: Headers) => Promise<void>;
  transport: (request: Request) => Promise<Response>;
  /** Bounds each attempt until its answer's headers have come. */
  requestTimeoutMs: number;
  enableRetry: boolean;
  /** See each attempt, at its origin. */
  hooks?: FizzyHooks;
  /** The error a timed-out last attempt rejects with. Defaults to `network`, naming the origin. */
  timeoutError?: () => Error;
}

/** Hop 1's answer, and the release of its bound: called once the answer has been dealt with. */
export interface HopAnswer {
  response: Response;
  release: () => void;
  /** Takes hop 1's listener off the caller's signal: called once a 2xx's body ends, fails or is cancelled. */
  detach: () => void;
}

/** Calls each hook, never letting one interrupt the download. */
export function callHook(fn: () => void): void {
  try {
    fn();
  } catch {
    // Hooks must not interrupt.
  }
}

export function hookResult(startTime: number, statusCode: number, error?: unknown): RequestResult {
  return {
    statusCode,
    durationMs: Math.round(performance.now() - startTime),
    fromCache: false,
    ...(error !== undefined ? { error: error instanceof Error ? error : new Error("The download request failed") } : {}),
  };
}

/**
 * Sends hop 1 under the request's own policy and returns its final answer: a
 * redirect (never followed), a 2xx, or a status no resend changed.
 */
export async function sendDownloadHop(request: ExecutorRequest, stack: DownloadHopStack): Promise<HopAnswer> {
  const { signal } = request;
  const { hooks } = stack;
  const origin = new URL(request.url).origin;
  // A hand-built request may lack the policy.
  const policy = request.retryPolicy ?? downloadRetryPolicy(stack.enableRetry);
  const backoff: RetryConfig = { ...policy, retryOn: [...policy.retryOn] };
  const maxAttempts = stack.enableRetry && request.idempotent ? policy.maxAttempts : 1;

  for (let attempt = 1; ; attempt++) {
    const info: RequestInfo = { method: "GET", url: origin, attempt };
    const headers = new Headers();
    if (!request.skipAuth) await stack.authenticate(headers);
    // The request's own headers go on after the strategy's, whose credentials they never replace.
    request.headers.forEach((value, name) => {
      if (!CREDENTIAL_HEADERS.has(name) || (request.skipAuth && name === "cookie")) headers.set(name, value);
    });

    // The timeout bounds hop 1 until its answer's headers have come, and for
    // anything but a 2xx until its body has been dealt with.
    const controller = new AbortController();
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      controller.abort(new DOMException("The download request timed out", "TimeoutError"));
    }, stack.requestTimeoutMs);
    const onAbort = () => controller.abort(signal!.reason);
    if (signal) {
      if (signal.aborted) controller.abort(signal.reason);
      else signal.addEventListener("abort", onAbort, { once: true });
    }
    const detach = () => signal?.removeEventListener("abort", onAbort);
    const interrupted = (error: unknown): Error =>
      timedOut
        ? new FizzyError("network", `The download request to ${origin} timed out`, {
            retryable: true,
            hint: "Check your network connection",
          })
        : error instanceof FizzyError
          ? error
          : Errors.network(`The download request to ${origin} failed`, withheldCause(error));
    const final = (failure: Error): Error => (timedOut && stack.timeoutError ? stack.timeoutError() : failure);

    const startTime = performance.now();
    callHook(() => hooks?.onRequestStart?.(info));
    let response: Response;
    try {
      const built = new Request(request.url, { method: "GET", headers, redirect: "manual", signal: controller.signal });
      response = await stack.transport(built);
    } catch (error) {
      clearTimeout(timer);
      detach();
      if (signal?.aborted) {
        callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, 0, signal.reason)));
        throw signal.reason;
      }
      if (error instanceof FizzyError && !error.retryable) {
        // The SDK's own refusal, or a transport's, is final.
        callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, 0, error)));
        throw error;
      }
      const failure = interrupted(error);
      callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, 0, failure)));
      if (attempt >= maxAttempts) throw final(failure);
      const delay = calculateBackoffDelay(backoff, attempt - 1);
      callHook(() => hooks?.onRetry?.(info, attempt + 1, failure, delay));
      await sleepUnlessAborted(delay, signal);
      continue;
    }
    callHook(() => hooks?.onRequestEnd?.(info, hookResult(startTime, response.status)));
    const ok = response.status >= 200 && response.status < 300;
    const release = () => {
      clearTimeout(timer);
      // A 2xx's body is the file: the caller's signal still cancels its reads.
      if (!ok) detach();
    };
    if (ok) release();
    if (attempt >= maxAttempts || !policy.retryOn.includes(response.status)) return { response, release, detach };

    const retryAfter = downloadRetryAfterMs(response);
    let failure: FizzyError;
    try {
      failure = await downloadStatusError(response, signal);
    } finally {
      release();
      detach();
    }
    const delay = retryAfter ?? calculateBackoffDelay(backoff, attempt - 1);
    callHook(() => hooks?.onRetry?.(info, attempt + 1, failure, delay));
    await sleepUnlessAborted(delay, signal);
  }
}

/**
 * {@link sendDownloadHop} for the default executor, which hands a Response
 * alone: its bound and its listener on the caller's signal end with its body.
 */
export async function downloadForExecutor(request: ExecutorRequest, stack: DownloadHopStack): Promise<Response> {
  const { response, release, detach } = await sendDownloadHop(request, stack);
  const done = () => {
    release();
    detach();
  };
  if (!response.body) {
    done();
    return response;
  }
  return new Response(endingWith(response.body, done), {
    status: response.status,
    statusText: response.statusText,
    headers: response.headers,
  });
}

/**
 * Maps a hop-1 status that is neither a redirect nor a 2xx, as for any
 * request. A 500 is not retryable here: hop 1 never resends one.
 */
export async function downloadStatusError(response: Response, signal: AbortSignal | undefined): Promise<FizzyError> {
  const mapped = await errorFromResponse(response, response.headers.get("X-Request-Id") ?? undefined);
  // The body's read swallows its own interruption: a cancel during it is the caller's.
  if (signal?.aborted) throw signal.reason;
  if (mapped.httpStatus !== 500 || !mapped.retryable) return mapped;
  return new FizzyError(mapped.code, mapped.message, {
    httpStatus: mapped.httpStatus,
    retryable: false,
    ...(mapped.hint !== undefined ? { hint: mapped.hint } : {}),
    ...(mapped.requestId !== undefined ? { requestId: mapped.requestId } : {}),
  });
}

/** `source` as it reads, calling `done` once when it ends, fails or is cancelled. */
export function endingWith(source: ReadableStream<Uint8Array> | null, done: () => void): ReadableStream<Uint8Array> {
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

export function emptyBody(): ReadableStream<Uint8Array> {
  return new ReadableStream<Uint8Array>({ start: (controller) => controller.close() });
}

/**
 * A fresh cause for a platform failure: its kind and code only. The
 * platform's message, cause chain and properties can quote the URL.
 */
export function withheldCause(error: unknown): Error {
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
