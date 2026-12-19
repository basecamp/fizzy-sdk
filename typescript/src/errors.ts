/**
 * Structured error types for the Fizzy SDK.
 *
 * Provides typed errors with error codes, hints, and exit codes
 * for CLI-friendly error handling.
 */

const MAX_ERROR_MESSAGE_LENGTH = 500;

export function truncateErrorMessage(s: string, maxLen: number = MAX_ERROR_MESSAGE_LENGTH): string {
  if (s.length <= maxLen) return s;
  return s.slice(0, maxLen - 3) + "...";
}

/**
 * Error codes for categorizing Fizzy API errors.
 */
export type ErrorCode =
  | "auth_required"
  | "forbidden"
  | "not_found"
  | "rate_limit"
  | "validation"
  | "ambiguous"
  | "network"
  | "api_error"
  | "usage"
  | "cache_miss";

/**
 * Options for creating a FizzyError.
 */
export interface FizzyErrorOptions {
  /** User-friendly hint for resolving the error */
  hint?: string;
  /** HTTP status code that caused the error */
  httpStatus?: number;
  /** Whether the operation can be retried */
  retryable?: boolean;
  /** Original error that caused this error */
  cause?: Error;
  /** Number of seconds to wait before retrying (for rate limits) */
  retryAfter?: number;
  /** Request ID from the server for debugging */
  requestId?: string;
  /** The response body of a 422, as received (see {@link FizzyError.body}) */
  body?: string;
  /** The `Idempotency-Key` a create sent, when it failed (basecamp-sdk SPEC §13 "The key on an ambiguous failure") */
  idempotencyKey?: string;
}

const EXIT_CODES: Record<ErrorCode, number> = {
  usage: 1,
  not_found: 2,
  auth_required: 3,
  forbidden: 4,
  rate_limit: 5,
  network: 6,
  api_error: 7,
  ambiguous: 8,
  validation: 9,
  cache_miss: 11, // A cache-only read found nothing; not retryable (basecamp-sdk's code)
};

/**
 * The header that marks a 504 answering a request carrying
 * `Cache-Control: only-if-cached`: RFC 9111's "nothing stored" answer, which
 * maps to `cache_miss` and is never retried. It is set where the request goes
 * out, from the headers actually sent (after the caller's headers and
 * `configure`), on a Response the SDK made for that one call (see
 * {@link noteCacheDirective}), and removed there from every other 504, so the
 * wire cannot set it.
 *
 * A header rather than the Response object's identity (basecamp-sdk keeps a
 * WeakSet of Responses): the classification is read after the app's client
 * middleware, which may hand on a copy (`response.clone()`,
 * `new Response(response.body, response)`). A copy keeps status and headers,
 * as the walk's Link and the retry's Retry-After already rely on; it keeps
 * no identity. A middleware that builds a new Response without the headers
 * gives up the mark with them.
 */
export const CACHE_MISS_HEADER = "X-Fizzy-Cache-Miss";

/** True when `headers` carries the `only-if-cached` request directive. */
export function carriesOnlyIfCached(headers: Headers): boolean {
  const value = headers.get("Cache-Control");
  if (!value) return false;
  return value
    .split(",")
    .some((directive) => directive.split("=")[0]!.trim().toLowerCase() === "only-if-cached");
}

/**
 * Records that `response` answered a request whose headers were `sent`, so the
 * status mapper and the retry loops can tell an only-if-cached 504 apart.
 * Returns the response to use from here on.
 *
 * The answer to a call follows that call's request, never the object: an
 * executor or transport may hand the same Response to several calls (a canned
 * `new Response(null, { status: 504 })`, a replayed answer), overlapping ones
 * too. So a 504 answering only-if-cached is replaced by a copy made for this
 * call alone, and that copy is marked; a 504 answering any other request that
 * carries the mark (from the wire, or an earlier call) is replaced by an unmarked copy. Every other
 * response passes through as it is.
 */
export function noteCacheDirective(sent: Headers, response: Response): Response {
  if (response.status !== 504) return response;
  const cacheOnly = carriesOnlyIfCached(sent);
  if (!cacheOnly && !response.headers.has(CACHE_MISS_HEADER)) return response;
  const own = copyForThisCall(response);
  if (cacheOnly) own.headers.set(CACHE_MISS_HEADER, "only-if-cached");
  else own.headers.delete(CACHE_MISS_HEADER);
  return own;
}

/**
 * A new Response with `response`'s status, headers, url and body. The body
 * stream moves to the copy rather than being teed; one already read or
 * locked cannot move, and the copy has none.
 */
function copyForThisCall(response: Response): Response {
  const stream = response.body;
  const body = stream && !response.bodyUsed && !stream.locked ? stream : null;
  const copy = new Response(body, {
    status: response.status,
    statusText: response.statusText,
    headers: new Headers(response.headers),
  });
  Object.defineProperty(copy, "url", { value: response.url });
  if (response.redirected) Object.defineProperty(copy, "redirected", { value: true });
  return copy;
}

/** A 504 answering an only-if-cached request: a cache miss, never retried. */
export function isOnlyIfCachedMiss(response: Response): boolean {
  return response.status === 504 && response.headers.has(CACHE_MISS_HEADER);
}

/**
 * Structured error class for Fizzy API errors.
 */
export class FizzyError extends Error {
  readonly code: ErrorCode;
  readonly hint?: string;
  readonly httpStatus?: number;
  readonly retryable: boolean;
  readonly retryAfter?: number;
  readonly requestId?: string;
  /**
   * The response body of a 422: Fizzy describes the fields it objected to
   * there, as Rails' `{"field": ["message", ...]}`. Undefined for every other
   * error, and for a 422 with an empty body.
   *
   * Held in a private field behind this getter: the caller reads it, but
   * no rendering shows it (`util.inspect`, with `showHidden` too,
   * `console.log` with `%o` or `%O`, a spread, `JSON.stringify`), so a
   * hook that renders the error it was handed (or a log line of it) never
   * prints the 422's text, which may echo a bearer value from the request (a
   * device's push token; basecamp-sdk SPEC §9 "Bearer Members Render
   * Redacted"). A non-enumerable own property was not enough: `%o` and
   * `showHidden` print those. `toJSON` never carried it.
   */
  get body(): string | undefined {
    return this.#body;
  }
  readonly #body?: string;
  /**
   * The `Idempotency-Key` the request sent, when it was a create that carries
   * one (a POST of an operation that is not idempotent; basecamp-sdk SPEC §13
   * "The key on an ambiguous failure"): the caller's, or the one the SDK
   * minted. A person or agent resending by hand within the server's window
   * resends under it, passing it back as the `Idempotency-Key` request
   * header. Undefined on every other request.
   */
  declare readonly idempotencyKey?: string;
  declare readonly cause?: Error;

  constructor(code: ErrorCode, message: string, options?: FizzyErrorOptions) {
    super(message);
    this.name = "FizzyError";
    this.code = code;
    this.hint = options?.hint;
    this.httpStatus = options?.httpStatus;
    this.retryable = options?.retryable ?? false;
    this.retryAfter = options?.retryAfter;
    this.requestId = options?.requestId;
    this.#body = options?.body;
    if (options?.idempotencyKey !== undefined) {
      Object.defineProperty(this, "idempotencyKey", { value: options.idempotencyKey, enumerable: true, configurable: true });
    }

    if (options?.cause) {
      this.cause = options.cause;
    }

    if (Error.captureStackTrace) {
      Error.captureStackTrace(this, FizzyError);
    }
  }

  get exitCode(): number {
    return EXIT_CODES[this.code];
  }

  toJSON(): Record<string, unknown> {
    return {
      name: this.name,
      code: this.code,
      message: this.message,
      hint: this.hint,
      httpStatus: this.httpStatus,
      retryable: this.retryable,
      retryAfter: this.retryAfter,
      requestId: this.requestId,
      idempotencyKey: this.idempotencyKey,
    };
  }
}

/**
 * A create that may or may not have happened (basecamp-sdk SPEC §13 "The
 * outcome-unknown error"): the server refused its `Idempotency-Key` without
 * running the request, because an earlier attempt under it failed after it
 * may have committed (409 `idempotency_outcome_unknown`), succeeded with an
 * answer it cannot replay (409 `idempotency_unreplayable`), or because the
 * key is older than the server's window (410 `idempotency_key_expired`).
 *
 * Check whether the create happened, or resend it under {@link idempotencyKey}
 * (the value the request sent). Never retryable. A {@link FizzyError} whose
 * `code` is `api_error` (exit code 7), as these statuses always mapped, so
 * the closed {@link ErrorCode} union gains no member and existing handling of
 * a 409 or 410 still sees it; match it by class.
 */
export class OutcomeUnknownError extends FizzyError {
  declare readonly idempotencyKey: string;
  declare readonly httpStatus: number;

  constructor(
    message: string,
    idempotencyKey: string,
    httpStatus: number,
    options?: Pick<FizzyErrorOptions, "hint" | "requestId">,
  ) {
    super("api_error", message, {
      hint: "Check whether the create happened, or resend it under the same Idempotency-Key",
      ...options,
      httpStatus,
      retryable: false,
      idempotencyKey,
    });
    this.name = "OutcomeUnknownError";
  }
}

/**
 * The `Idempotency-Key` each response's request sent as a keyed create,
 * recorded at the send boundary from the key the SDK sent, so the status
 * mapper can name it on the error (basecamp-sdk SPEC §13).
 *
 * The Response object's identity, as basecamp-sdk keeps it, rather than a
 * header like {@link CACHE_MISS_HEADER}: a header would need stripping from
 * the wire's own copy and would be shown to the caller on `response`. An app
 * `client.use()` middleware that hands on a copy of a keyed create's error
 * response gives up the mark: the error then maps as the status always did,
 * without the key (a refusal included, which maps as plain `api_error`).
 */
const keyedResponses = new WeakMap<Response, string>();

/** Records that `response` answered a keyed create that sent `key`. Returns the response. */
export function noteIdempotencyKey(response: Response, key: string | null | undefined): Response {
  if (key) keyedResponses.set(response, key);
  return response;
}

/** The key the request `response` answered sent as a keyed create, if it was one. */
export function idempotencyKeyOf(response: Response): string | undefined {
  return keyedResponses.get(response);
}

/**
 * Adds a keyed create's `key` to `error`, the error it failed with, when that
 * is the SDK's own and carries none yet (the same instance, which keeps its
 * type and code). Anything else passes as it is.
 */
export function withIdempotencyKey<T>(error: T, key: string | null | undefined): T {
  if (key && error instanceof FizzyError && error.idempotencyKey === undefined) {
    Object.defineProperty(error, "idempotencyKey", { value: key, enumerable: true, configurable: true });
  }
  return error;
}

/**
 * The refusals that leave a keyed create's outcome unknown (basecamp-sdk SPEC
 * §13 "Refusals"), from the status and the error body's `code`. Fizzy's
 * refusal body is `{"error": "...", "code": "idempotency_..."}`.
 */
export function isOutcomeUnknownRefusal(status: number, body: unknown): boolean {
  const code = typeof body === "object" && body !== null ? (body as { code?: unknown }).code : undefined;
  return (status === 409 && (code === "idempotency_outcome_unknown" || code === "idempotency_unreplayable"))
    || (status === 410 && code === "idempotency_key_expired");
}

/**
 * Factory functions for creating common error types.
 */
export const Errors = {
  auth: (hint?: string, cause?: Error): FizzyError =>
    new FizzyError("auth_required", "Authentication required", {
      hint: hint ?? "Check your access token or cookie session",
      httpStatus: 401,
      cause,
    }),

  forbidden: (hint?: string, cause?: Error): FizzyError =>
    new FizzyError("forbidden", "Access denied", {
      hint: hint ?? "You do not have permission to access this resource",
      httpStatus: 403,
      cause,
    }),

  notFound: (resource: string, id?: number | string): FizzyError =>
    new FizzyError(
      "not_found",
      id ? `${resource} ${id} not found` : `${resource} not found`,
      { httpStatus: 404 }
    ),

  rateLimit: (retryAfter?: number, cause?: Error): FizzyError =>
    new FizzyError("rate_limit", "Rate limit exceeded", {
      retryable: true,
      httpStatus: 429,
      hint: retryAfter ? `Retry after ${retryAfter} seconds` : "Please slow down requests",
      retryAfter,
      cause,
    }),

  validation: (message: string, hint?: string): FizzyError =>
    new FizzyError("validation", message, {
      httpStatus: 400,
      hint,
    }),

  ambiguous: (resource: string, matches: string[]): FizzyError => {
    const hint = matches.length > 0 && matches.length <= 5
      ? `Did you mean: ${matches.join(", ")}`
      : "Be more specific";
    return new FizzyError("ambiguous", `Ambiguous ${resource}`, { hint });
  },

  network: (message: string, cause?: Error): FizzyError =>
    new FizzyError("network", message, {
      retryable: true,
      hint: "Check your network connection",
      cause,
    }),

  apiError: (
    message: string,
    httpStatus?: number,
    options?: Pick<FizzyErrorOptions, "hint" | "retryable" | "requestId" | "cause">
  ): FizzyError =>
    new FizzyError("api_error", message, {
      httpStatus,
      ...options,
    }),
};

/**
 * Creates a FizzyError from an HTTP response.
 *
 * `readBody` is the body when something already read it off `response`, as
 * openapi-fetch does for an error: the value the text parsed as JSON, or the
 * text itself where it did not parse. It is read as that value, never parsed
 * again; a 422's {@link FizzyError.body} is then the value re-serialized as
 * compact JSON (or the text, for a string), not the bytes as sent.
 *
 * A response that answered a keyed create (basecamp-sdk SPEC §13 "Idempotency
 * Keys") maps to {@link OutcomeUnknownError} when it is a refusal that leaves
 * the create's outcome unknown, and otherwise to the error its status always
 * mapped to, carrying the key the create sent as `idempotencyKey`.
 */
export async function errorFromResponse(
  response: Response,
  requestId?: string,
  readBody?: unknown
): Promise<FizzyError> {
  return withIdempotencyKey(await mapStatus(response, requestId, readBody), keyedResponses.get(response));
}

async function mapStatus(
  response: Response,
  requestId: string | undefined,
  readBody: unknown,
): Promise<FizzyError> {
  const httpStatus = response.status;
  const retryAfter = parseRetryAfter(response.headers.get("Retry-After"));

  let message = response.statusText || "Request failed";
  let hint: string | undefined;

  let text = "";
  let body: unknown;
  if (readBody !== undefined) {
    body = readBody;
    text = typeof readBody === "string" ? readBody : JSON.stringify(readBody);
  } else {
    try {
      text = await response.text();
      body = JSON.parse(text);
    } catch {
      // Body could not be read, or is not JSON
    }
  }

  if (typeof body === "object" && body !== null) {
    if ("error" in body && typeof body.error === "string") {
      message = truncateErrorMessage(body.error);
    }
    if ("error_description" in body && typeof body.error_description === "string") {
      hint = truncateErrorMessage(body.error_description);
    }
  }

  const key = keyedResponses.get(response);
  if (key !== undefined && isOutcomeUnknownRefusal(httpStatus, body)) {
    return new OutcomeUnknownError(
      message === (response.statusText || "Request failed") ? "The create may or may not have happened" : message,
      key,
      httpStatus,
      { requestId, ...(hint ? { hint } : {}) },
    );
  }

  switch (httpStatus) {
    case 401:
      return new FizzyError("auth_required", message, { httpStatus, hint, requestId });
    case 403:
      return new FizzyError("forbidden", message, { httpStatus, hint, requestId });
    case 404:
      return new FizzyError("not_found", message, { httpStatus, hint, requestId });
    case 429:
      return new FizzyError("rate_limit", message, {
        httpStatus,
        retryable: true,
        retryAfter,
        hint: retryAfter ? `Retry after ${retryAfter} seconds` : hint,
        requestId,
      });
    case 400:
      return new FizzyError("validation", message, { httpStatus, hint, requestId });
    case 422:
      return new FizzyError("validation", truncateErrorMessage(validationMessage(body)), {
        httpStatus,
        hint,
        requestId,
        ...(text !== "" ? { body: text } : {}),
      });
    case 504:
      // A 504 answering only-if-cached is RFC 9111's "nothing stored", not a
      // gateway failure: the request asked not to reach the origin, so a
      // resend cannot change the answer.
      if (isOnlyIfCachedMiss(response)) {
        return new FizzyError("cache_miss", message, {
          httpStatus,
          retryable: false,
          hint: "Nothing is cached for this request; read it without only-if-cached to fetch it.",
          requestId,
        });
      }
      return new FizzyError("api_error", message, { httpStatus, retryable: true, hint, requestId });
    default: {
      const retryable = httpStatus >= 500 && httpStatus < 600;
      return new FizzyError("api_error", message, {
        httpStatus,
        retryable,
        hint,
        requestId,
      });
    }
  }
}

function parseRetryAfter(value: string | null): number | undefined {
  if (!value) return undefined;

  const seconds = parseInt(value, 10);
  if (!isNaN(seconds) && seconds > 0) {
    return seconds;
  }

  const date = Date.parse(value);
  if (!isNaN(date)) {
    const diffMs = date - Date.now();
    if (diffMs > 0) {
      return Math.ceil(diffMs / 1000);
    }
  }

  return undefined;
}

/**
 * Type guard to check if an error is a FizzyError.
 */
export function isFizzyError(error: unknown): error is FizzyError {
  return error instanceof FizzyError;
}

/**
 * Type guard to check if an error is a specific type of FizzyError.
 */
export function isErrorCode(error: unknown, code: ErrorCode): error is FizzyError {
  return isFizzyError(error) && error.code === code;
}

/**
 * The message for a 422. Fizzy answers one with `{"error": "..."}`, or with
 * Rails' per-field errors, `{"avatar": ["must be a JPEG, PNG, GIF, or WebP
 * image"]}` (Fizzy's docs/api/README.md, "Error Responses"). The message is
 * the server's own non-empty `error` string, then its `message` string;
 * failing those, the field errors, each `field: message, message`, joined
 * with `; ` in sorted key order (code point order, as every SDK sorts, so
 * the message does not depend on how a JSON parser orders keys); failing that,
 * "Validation failed". A field's value counts when it is a non-empty string
 * or a list of strings (empty strings and nulls dropped); any other value,
 * including a `message` or `error` that is not a string, is skipped as a
 * message, though a list-valued one is rendered as a field like any other.
 */
function validationMessage(parsed: unknown): string {
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    return "Validation failed";
  }
  const body = parsed as Record<string, unknown>;
  if (typeof body.error === "string" && body.error !== "") return body.error;
  if (typeof body.message === "string" && body.message !== "") return body.message;
  const parts: string[] = [];
  for (const field of Object.keys(body).sort(compareCodePoints)) {
    const messages = fieldMessages(body[field]);
    if (messages.length > 0) parts.push(`${field}: ${messages.join(", ")}`);
  }
  return parts.length > 0 ? parts.join("; ") : "Validation failed";
}

/** A field's messages: one non-empty string, or a list of strings and nulls. */
function fieldMessages(value: unknown): string[] {
  if (typeof value === "string") return value === "" ? [] : [value];
  if (!Array.isArray(value)) return [];
  if (!value.every((m) => typeof m === "string" || m === null)) return [];
  return value.filter((m): m is string => typeof m === "string" && m !== "");
}

/**
 * Orders strings by code point, the order Go, Ruby and Rust give a byte-wise
 * UTF-8 sort, where the default sort compares UTF-16 code units.
 */
function compareCodePoints(a: string, b: string): number {
  const x = Array.from(a);
  const y = Array.from(b);
  for (let i = 0; i < Math.min(x.length, y.length); i++) {
    const d = x[i]!.codePointAt(0)! - y[i]!.codePointAt(0)!;
    if (d !== 0) return d;
  }
  return x.length - y.length;
}
