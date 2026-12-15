/**
 * The retry policy shared by the client's own retry middleware and the
 * default executor: each operation's declared policy (generated metadata),
 * the backoff between attempts, and a wait the call's signal cancels.
 */

import { createRequire } from "node:module";
import { retryAfterSeconds } from "./errors.js";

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

/** The longest Retry-After the SDK waits out; past it the answer goes back to the caller, not resent. */
export const MAX_RETRY_AFTER_SECONDS = 60;


export const metadata = require("./generated/metadata.json") as OperationMetadata;

/** An operation's declared retry policy, or the default when it declares none. */
export function retryConfigFor(operation: string | undefined): RetryConfig {
  const declared = operation ? metadata.operations[operation]?.retry : undefined;
  return declared ? ({ ...DEFAULT_RETRY_CONFIG, ...declared } as RetryConfig) : DEFAULT_RETRY_CONFIG;
}

/**
 * The wait before the next attempt: the Retry-After (in seconds) a 429 or 503
 * asks for, else the backoff. A 503's counts only when it asks for some wait:
 * a zero is the backoff, as no value is. `undefined` when either asks for
 * longer than {@link MAX_RETRY_AFTER_SECONDS}: the answer is final, and goes
 * back to the caller as the error it maps to.
 */
export function retryDelay(response: Response, config: RetryConfig, attempt: number): number | undefined {
  const status = response.status;
  if (status === 429 || status === 503) {
    const seconds = retryAfterSeconds(response.headers.get("Retry-After"));
    if (seconds !== undefined && (status === 429 || seconds > 0)) {
      return seconds > MAX_RETRY_AFTER_SECONDS ? undefined : seconds * 1000;
    }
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
