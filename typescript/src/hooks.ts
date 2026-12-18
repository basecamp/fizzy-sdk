/**
 * Observability hooks system for the Fizzy SDK.
 *
 * Provides a way to observe API operations and HTTP requests
 * without modifying the core client logic.
 */

import { PATH_TO_OPERATION } from "./generated/path-mapping.js";

/**
 * Information about a high-level service operation.
 */
export interface OperationInfo {
  /** Service name (e.g., "Cards", "Boards") */
  service: string;
  /** Operation name (e.g., "List", "Get", "Create") */
  operation: string;
  /** Type of resource being accessed */
  resourceType: string;
  /** Whether this operation modifies data */
  isMutation: boolean;
  /** Board ID if the operation is scoped to a board */
  boardId?: number;
  /** Resource ID if the operation targets a specific resource */
  resourceId?: number;
}

/**
 * Information about an HTTP request.
 */
export interface RequestInfo {
  /** HTTP method */
  method: string;
  /** Full request URL */
  url: string;
  /** Current attempt number (1-based) */
  attempt: number;
}

/**
 * Result of an HTTP request.
 */
export interface RequestResult {
  /** HTTP status code */
  statusCode: number;
  /** Request duration in milliseconds */
  durationMs: number;
  /** Whether the response was served from cache */
  fromCache: boolean;
  /** Error if the request failed */
  error?: Error;
}

/**
 * Result of an operation.
 */
export interface OperationResult {
  /** Error if the operation failed */
  error?: Error;
  /** Operation duration in milliseconds */
  durationMs: number;
}

/**
 * Hooks interface for observing SDK operations.
 * All hooks are optional — implement only what you need.
 */
export interface FizzyHooks {
  /** Called when a service operation starts. */
  onOperationStart?(info: OperationInfo): void;
  /** Called when a service operation completes (success or failure). */
  onOperationEnd?(info: OperationInfo, result: OperationResult): void;
  /** Called when an HTTP request starts (including retries). */
  onRequestStart?(info: RequestInfo): void;
  /** Called when an HTTP request completes (including retries). */
  onRequestEnd?(info: RequestInfo, result: RequestResult): void;
  /** Called before a retry attempt. */
  onRetry?(info: RequestInfo, attempt: number, error: Error, delayMs: number): void;
}

/**
 * Combines multiple hooks into a single hooks object.
 */
export function chainHooks(...hooks: FizzyHooks[]): FizzyHooks {
  const activeHooks = hooks.filter(Boolean);

  if (activeHooks.length === 0) return {};
  if (activeHooks.length === 1) return activeHooks[0]!;

  return {
    onOperationStart: (info) => {
      for (const h of activeHooks) {
        try { h.onOperationStart?.(info); } catch { /* hooks must not interrupt */ }
      }
    },

    onOperationEnd: (info, result) => {
      for (const h of activeHooks) {
        try { h.onOperationEnd?.(info, result); } catch { /* hooks must not interrupt */ }
      }
    },

    onRequestStart: (info) => {
      for (const h of activeHooks) {
        try { h.onRequestStart?.(info); } catch { /* hooks must not interrupt */ }
      }
    },

    onRequestEnd: (info, result) => {
      for (const h of activeHooks) {
        try { h.onRequestEnd?.(info, result); } catch { /* hooks must not interrupt */ }
      }
    },

    onRetry: (info, attempt, error, delayMs) => {
      for (const h of activeHooks) {
        try { h.onRetry?.(info, attempt, error, delayMs); } catch { /* hooks must not interrupt */ }
      }
    },
  };
}

/**
 * Every literal segment of every route the SDK knows (`boards`, `devices`,
 * `access_tokens`, ...), each less a `.json` suffix, from the generated route
 * table.
 */
const ROUTE_LITERALS: ReadonlySet<string> = new Set(
  Object.keys(PATH_TO_OPERATION).flatMap((key) =>
    key
      .slice(key.indexOf(":") + 1)
      .split("/")
      .filter((segment) => segment !== "" && !segment.includes("{"))
      .map((segment) => segment.replace(/\.json$/, "")),
  ),
);

/**
 * A request URL as the SDK's own hooks print it: the origin, and the path with
 * every segment that isn't a route literal replaced by `*` (a `.json` suffix
 * kept), never the query or fragment. A path segment can be an id, a device's
 * push token or another value that acts as a credential, and a query can be
 * signed; a route's literals are the SDK's own. A URL that doesn't parse
 * prints as a placeholder.
 *
 * In `/999/devices/abc`, `999` and `abc` each print as `*`; in
 * `/999/boards/x7.json`, `x7.json` prints as `*.json`.
 */
export function projectRequestUrl(url: string): string {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return "<unparsable URL>";
  }
  const origin = parsed.protocol === "http:" || parsed.protocol === "https:" ? parsed.origin : `${parsed.protocol}//*`;
  const path = parsed.pathname
    .split("/")
    .map((segment) => {
      if (segment === "") return segment;
      const json = segment.endsWith(".json");
      const bare = json ? segment.slice(0, -".json".length) : segment;
      if (ROUTE_LITERALS.has(bare)) return segment;
      return json ? "*.json" : "*";
    })
    .join("/");
  return `${origin}${path}`;
}

/**
 * Options for console logging hooks.
 */
export interface ConsoleHooksOptions {
  logOperations?: boolean;
  logRequests?: boolean;
  logRetries?: boolean;
  minDurationMs?: number;
  logger?: Pick<Console, "log" | "warn" | "error">;
}

/**
 * Creates hooks that log to the console. A request's URL is printed as
 * {@link projectRequestUrl} renders it: origin and route literals only.
 */
export function consoleHooks(options: ConsoleHooksOptions = {}): FizzyHooks {
  const {
    logOperations = true,
    logRequests = false,
    logRetries = true,
    minDurationMs = 0,
    logger = console,
  } = options;

  return {
    onOperationStart: logOperations
      ? (info) => {
          const mutation = info.isMutation ? " [mutation]" : "";
          const resource = info.resourceId ? ` #${info.resourceId}` : "";
          const board = info.boardId ? ` (board: ${info.boardId})` : "";
          logger.log(`[Fizzy] ${info.service}.${info.operation}${resource}${board}${mutation}`);
        }
      : undefined,

    onOperationEnd: logOperations
      ? (info, result) => {
          if (result.durationMs < minDurationMs) return;
          const duration = `${result.durationMs}ms`;
          if (result.error) {
            logger.error(
              `[Fizzy] ${info.service}.${info.operation} failed (${duration}):`,
              result.error.message
            );
          } else {
            logger.log(`[Fizzy] ${info.service}.${info.operation} completed (${duration})`);
          }
        }
      : undefined,

    onRequestStart: logRequests
      ? (info) => {
          const retry = info.attempt > 1 ? ` (attempt ${info.attempt})` : "";
          logger.log(`[Fizzy] -> ${info.method} ${projectRequestUrl(info.url)}${retry}`);
        }
      : undefined,

    onRequestEnd: logRequests
      ? (info, result) => {
          if (result.durationMs < minDurationMs) return;
          const cache = result.fromCache ? " (cached)" : "";
          const status = result.error ? "error" : result.statusCode;
          logger.log(`[Fizzy] <- ${info.method} ${projectRequestUrl(info.url)} ${status} (${result.durationMs}ms)${cache}`);
        }
      : undefined,

    onRetry: logRetries
      ? (info, attempt, error, delayMs) => {
          logger.warn(
            `[Fizzy] Retrying ${info.method} ${projectRequestUrl(info.url)} (attempt ${attempt + 1}, waiting ${delayMs}ms): ${error.message}`
          );
        }
      : undefined,
  };
}

/**
 * Creates a no-op hooks object.
 */
export function noopHooks(): FizzyHooks {
  return {};
}

/**
 * Internal helper to safely invoke a hook.
 */
export function safeInvoke<K extends keyof FizzyHooks>(
  hooks: FizzyHooks | undefined,
  hookName: K,
  ...args: Parameters<NonNullable<FizzyHooks[K]>>
): void {
  if (!hooks) return;
  const hook = hooks[hookName];
  if (!hook) return;
  try {
    (hook as (...a: unknown[]) => void)(...args);
  } catch (err) {
    console.error(`Hook ${hookName} error:`, err);
  }
}
