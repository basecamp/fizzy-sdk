/**
 * The retry policy shared by the client's own retry middleware and the
 * default executor: each operation's declared policy (generated metadata),
 * the backoff between attempts, and a wait the call's signal cancels.
 */

import { createRequire } from "node:module";

const require = createRequire(import.meta.url);

export interface OperationMetadata {
  operations: Record<string, {
    retry?: RetryConfig;
    idempotent?: { natural: boolean };
  }>;
}

export interface RetryConfig {
  maxAttempts: number;
  baseDelayMs: number;
  backoff: "exponential" | "linear" | "constant";
  retryOn: number[];
}

export const DEFAULT_RETRY_CONFIG: RetryConfig = {
  maxAttempts: 3,
  baseDelayMs: 1000,
  backoff: "exponential",
  retryOn: [429, 503],
};

export const MAX_JITTER_MS = 100;


export const metadata = require("./generated/metadata.json") as OperationMetadata;

/** An operation's declared retry policy, or the default when it declares none. */
export function retryConfigFor(operation: string | undefined): RetryConfig {
  const declared = operation ? metadata.operations[operation]?.retry : undefined;
  return declared ? ({ ...DEFAULT_RETRY_CONFIG, ...declared } as RetryConfig) : DEFAULT_RETRY_CONFIG;
}

/**
 * The wait before the next attempt: a 429's Retry-After (in seconds) when it
 * has one, else the backoff. A 409 reaches here only as a keyed create's
 * `idempotency_in_progress` (basecamp-sdk SPEC §13 "Retry"), whose
 * Retry-After is honoured too, as is a keyed create's 503 (`keyed`), such as
 * `idempotency_unavailable`.
 */
export function retryDelay(response: Response, config: RetryConfig, attempt: number, keyed = false): number {
  if (response.status === 429 || response.status === 409 || (keyed && response.status === 503)) {
    const ra = response.headers.get("Retry-After");
    const sec = ra ? parseInt(ra, 10) : NaN;
    if (!isNaN(sec)) return sec * 1000;
  }
  return calculateBackoffDelay(config, attempt);
}

export function calculateBackoffDelay(config: RetryConfig, attempt: number): number {
  const base = config.baseDelayMs;
  let delay: number;

  switch (config.backoff) {
    case "exponential":
      delay = base * Math.pow(2, attempt);
      break;
    case "linear":
      delay = base * (attempt + 1);
      break;
    case "constant":
    default:
      delay = base;
  }

  const jitter = Math.random() * MAX_JITTER_MS;
  return delay + jitter;
}

/** Waits `ms`, rejecting with the signal's reason as soon as it aborts. */
export function sleepUnlessAborted(ms: number, signal: AbortSignal | null | undefined): Promise<void> {
  if (signal?.aborted) return Promise.reject(signal.reason);
  return new Promise((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer);
      reject(signal!.reason);
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    signal?.addEventListener("abort", onAbort, { once: true });
  });
}
