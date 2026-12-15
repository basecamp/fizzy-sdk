/**
 * How much of an answer's body the SDK reads, at the point it comes off the
 * transport (the Go SDK's limits). A success body past
 * MAX_RESPONSE_BODY_BYTES is refused: one declared past it before a byte is
 * read, one that runs past it on the chunk that would cross it, and the
 * stream beneath is cancelled there, so nothing reads on. An error body is
 * read to MAX_ERROR_BODY_BYTES and ends there, the moment it fills it: the
 * prefix stands in for the body, and the status keeps its mapping.
 *
 * The body is limited by handing on a Response whose stream reads through the
 * transport's, rather than by reading it here: openapi-fetch, the ETag store,
 * a page walk and the error mapping each read the body their own way, and the
 * limit holds under all of them.
 */

import { FizzyError } from "./errors.js";

/** The most of a success body the SDK reads (50 MB); past it the call is refused. */
export const MAX_RESPONSE_BODY_BYTES = 50 * 1024 * 1024;

/** The most of an error body the SDK reads (1 MB); past it the prefix is the body. */
export const MAX_ERROR_BODY_BYTES = 1 * 1024 * 1024;

/** Responses already limited here, so a second boundary hands them on as they are. */
const limited = new WeakSet<Response>();

/** Statuses whose Response can carry no body. */
const NULL_BODY_STATUSES = new Set([101, 103, 204, 205, 304]);

function tooLarge(limit: number, status: number): FizzyError {
  return new FizzyError("api_error", `Response body exceeds ${limit} byte limit`, {
    httpStatus: status,
    retryable: false,
  });
}

/** The declared Content-Length, when it is one: digits only, else no value. */
function declaredLength(response: Response): number | undefined {
  const value = response.headers.get("Content-Length")?.trim();
  return value !== undefined && /^\d+$/.test(value) ? Number(value) : undefined;
}

/**
 * `response`, its body limited as above. Throws the refusal (an `api_error`,
 * not retryable) for a success body declared past its limit; one that runs
 * past it fails the read with the same error. A response with no body, one
 * whose body is already read or locked, and one that can't be rebuilt (an
 * opaque redirect) pass as they are.
 */
export function limitResponseBody(response: Response): Response {
  const source = response.body;
  const status = response.status;
  if (
    limited.has(response) || !source || response.bodyUsed || source.locked ||
    status < 200 || status > 599 || NULL_BODY_STATUSES.has(status)
  ) {
    return response;
  }
  const isError = status >= 400;
  const limit = isError ? MAX_ERROR_BODY_BYTES : MAX_RESPONSE_BODY_BYTES;
  const declared = declaredLength(response);
  if (!isError && declared !== undefined && declared > limit) {
    // Not awaited: a tee branch's cancel settles only once the other branch
    // is done (see redirect.ts).
    void source.cancel().catch(() => {});
    throw tooLarge(limit, status);
  }

  let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
  let read = 0;
  const stop = () => { void reader?.cancel().catch(() => {}); };
  const body = new ReadableStream<Uint8Array>({
    async pull(controller) {
      reader ??= source.getReader();
      const { done, value } = await reader.read();
      if (done) return controller.close();
      if (read + value.byteLength <= limit) {
        read += value.byteLength;
        controller.enqueue(value);
        // An error body that fills its limit ends here: waiting for a byte
        // past it would hang on a server that stops sending. A success body
        // reads on, to tell one exactly at its limit from one past it.
        if (isError && read === limit) {
          stop();
          controller.close();
        }
        return;
      }
      stop();
      if (!isError) return controller.error(tooLarge(limit, status));
      if (limit > read) controller.enqueue(value.subarray(0, limit - read));
      read = limit;
      controller.close();
    },
    cancel(reason) {
      return reader ? reader.cancel(reason) : source.cancel(reason);
    },
  }, { highWaterMark: 0 });

  const headers = new Headers(response.headers);
  // A prefix is not the length the server declared.
  if (isError && declared !== undefined && declared > limit) headers.delete("Content-Length");
  const copy = new Response(body, { status, statusText: response.statusText, headers });
  if (response.url) Object.defineProperty(copy, "url", { value: response.url, configurable: true });
  if (response.redirected) Object.defineProperty(copy, "redirected", { value: true, configurable: true });
  limited.add(copy);
  return copy;
}

/**
 * The text of `response`'s body, read to at most `limit` bytes: the prefix
 * when the body runs longer, the reading stopped and the rest cancelled.
 */
export async function readTextPrefix(response: Response, limit: number): Promise<string> {
  const source = response.body;
  if (!source) return "";
  const reader = source.getReader();
  const chunks: Uint8Array[] = [];
  let read = 0;
  try {
    while (read < limit) {
      const { done, value } = await reader.read();
      if (done) break;
      const take = Math.min(value.byteLength, limit - read);
      chunks.push(take === value.byteLength ? value : value.subarray(0, take));
      read += take;
    }
    if (read >= limit) void reader.cancel().catch(() => {});
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(read);
  let at = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, at);
    at += chunk.byteLength;
  }
  return new TextDecoder().decode(bytes);
}
