/**
 * `UploadsService.upload` — a file to Active Storage in one call (README "Uploads").
 *
 * A hand-written composite over the generated CreateDirectUpload, ported from
 * basecamp-sdk's attachments.upload (#1159, #1187) with Fizzy's differences:
 *
 * - The bytes go to the `direct_upload.url` the create answers. Fizzy has no API
 *   route for the PUT (basecamp PUTs to an sgid route on its own origin and
 *   never follows that URL), so there is no generated operation for it: the
 *   composite follows the URL itself, as a "storage hop" that is not an API
 *   request. The URL is a credential (a Disk token, or an S3 presigned query)
 *   and authenticates the PUT by itself.
 * - `Content-MD5` is not optional: Active Storage requires the checksum at create,
 *   so every source is hashed before anything is sent, and a stream that can be
 *   read only once is refused (usage) rather than held in memory.
 * - No 24-hour window and no 507 hint. The URL expires after a lifetime the
 *   server sets (ActiveStorage.service_urls_for_direct_uploads_expire_in), so
 *   no hint or doc names one; its refusals get their own hints.
 * - The result is an UploadedFile, and its tag is `<action-text-attachment>`.
 *
 * The storage hop never goes through the request executor, the auth strategy,
 * the caller's `fetch`, the ETag cache or the caller's request headers, on a
 * same-origin URL too: it is a fresh Request on the platform fetch, with
 * `credentials: "omit"` and `redirect: "manual"`, carrying exactly the headers
 * the create answered, an exact Content-Length and the SDK's User-Agent. It
 * fires no request hooks, and nothing it raises renders more of the URL than
 * its origin.
 */

import { FizzyError, Errors, errorFromResponse } from "../errors.js";
import { UploadsService as GeneratedUploadsService } from "../generated/services/uploads.js";
import type { FizzyHooks } from "../hooks.js";
import type { OperationInfo } from "../hooks.js";
import type { RawClient } from "./base.js";
import { snapshotRequestOptions, type RequestOptions } from "../request-options.js";
import { base64, blobContentMD5, contentMD5, createMd5, readUnlessAborted } from "../md5.js";
import { isLocalhost } from "../security.js";
import { DEFAULT_RETRY_CONFIG, calculateBackoffDelay, sleepUnlessAborted } from "../retry.js";

/**
 * A stream of a file's bytes, with its exact length. `stream` opens a fresh stream
 * each time it is called: once to hash the file before the create, and once
 * per PUT attempt, each from byte zero. Every opening must yield the same
 * bytes; one that doesn't is refused (usage) before the storage service has
 * the whole file.
 *
 * A chunk the stream has handed over (enqueued) must stay unchanged until it
 * is read: a producer that rewrites one buffer on each pull must enqueue a
 * copy, `controller.enqueue(buffer.slice())` for a Uint8Array (a Node Buffer:
 * `new Uint8Array(buffer)`, since its slice() shares memory).
 */
export interface UploadStreamSource {
  stream: () => ReadableStream<Uint8Array>;
  /** The stream's exact length in bytes. */
  size: number;
}

/**
 * What `upload` reads a file from. Bytes and an ArrayBuffer are copied at the
 * call, so a caller changing them afterwards changes nothing sent. On Node, a
 * file on disk goes as `await fs.openAsBlob(path)` (read from disk, never held
 * whole) or as `{ stream: () => Readable.toWeb(fs.createReadStream(path)), size }`.
 * A bare ReadableStream can be read only once, and the file must be read twice
 * (hashed, then sent), so it is refused.
 */
export type UploadSource = Uint8Array | ArrayBuffer | Blob | UploadStreamSource;

/** Options for {@link UploadsService.upload}. */
export interface UploadOptions {
  /** The file's name. Defaults to a `File`'s own name; required for bytes, a plain `Blob` or a stream. */
  filename?: string;
  /** The file's MIME type; `""` counts as unset. Defaults to a `Blob`'s own non-empty type, then the type the filename's extension names, else `application/octet-stream`. */
  contentType?: string;
  /**
   * Upload progress during the PUT: bytes sent so far and the total. A stream
   * reports each chunk as it goes out; bytes and a Blob, which the platform
   * sends whole, report on completion. A resend starts again from 0. A
   * throwing callback never fails the upload.
   */
  onProgress?: (bytesSent: number, totalBytes: number) => void;
}

/** The hints a refused storage PUT gets when it carries none, the same words in every SDK. */
export const UPLOAD_HINTS = {
  403: "The storage service refused the upload: its URL has expired, or the request didn't match the size, type or checksum it was made for. Start a new upload.",
  404: "The upload's URL has expired or was never valid. Start a new upload.",
  422: "The file sent didn't match the size, type or checksum its upload was created with.",
} as const;

/** An uploaded file: its `signedId` sets a card's image, its `attachableSgid` embeds it in rich text. */
export class UploadedFile {
  constructor(
    readonly signedId: string,
    readonly attachableSgid: string,
    readonly filename: string,
    readonly contentType: string,
    readonly byteSize: number,
  ) {}

  /**
   * The `<action-text-attachment>` tag that embeds this file in rich text (a card's
   * description, a comment's body), with a caption when one is given. Each
   * attribute value is escaped for an HTML attribute.
   */
  richTextTag(caption?: string): string {
    const captionAttr = caption === undefined ? "" : ` caption="${escapeAttribute(caption)}"`;
    return `<action-text-attachment sgid="${escapeAttribute(this.attachableSgid)}"${captionAttr}></action-text-attachment>`;
  }
}

/** Escapes a value for a double-quoted HTML attribute: `&` `<` `>` `"` `'`. */
function escapeAttribute(value: string): string {
  return value
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

/** Content types by extension, for a caller that names none. */
const CONTENT_TYPES: Readonly<Record<string, string>> = {
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  gif: "image/gif",
  webp: "image/webp",
  svg: "image/svg+xml",
  heic: "image/heic",
  heif: "image/heif",
  bmp: "image/bmp",
  tif: "image/tiff",
  tiff: "image/tiff",
  ico: "image/vnd.microsoft.icon",
  pdf: "application/pdf",
  txt: "text/plain",
  md: "text/markdown",
  csv: "text/csv",
  html: "text/html",
  htm: "text/html",
  css: "text/css",
  js: "text/javascript",
  json: "application/json",
  xml: "application/xml",
  zip: "application/zip",
  gz: "application/gzip",
  tar: "application/x-tar",
  rtf: "application/rtf",
  doc: "application/msword",
  docx: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  xls: "application/vnd.ms-excel",
  xlsx: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
  ppt: "application/vnd.ms-powerpoint",
  pptx: "application/vnd.openxmlformats-officedocument.presentationml.presentation",
  key: "application/vnd.apple.keynote",
  pages: "application/vnd.apple.pages",
  numbers: "application/vnd.apple.numbers",
  mp3: "audio/mpeg",
  m4a: "audio/mp4",
  wav: "audio/wav",
  mp4: "video/mp4",
  m4v: "video/x-m4v",
  mov: "video/quicktime",
  webm: "video/webm",
};

/** The type `filename`'s extension names, if the table knows it. */
export function contentTypeForFilename(filename: string): string | undefined {
  const dot = filename.lastIndexOf(".");
  if (dot < 0) return undefined;
  const extension = filename.slice(dot + 1).toLowerCase();
  // Own keys only: "notes.constructor" must not read Object.prototype.
  return Object.hasOwn(CONTENT_TYPES, extension) ? CONTENT_TYPES[extension] : undefined;
}

/**
 * What the storage hop needs from the client that built the service. The
 * client sets it (createFizzyClient); a service built over a bare
 * openapi-fetch client gets {@link DEFAULT_STORAGE_HOP}.
 */
export interface StorageHopSettings {
  /** The User-Agent the PUT carries. */
  userAgent: string;
  /** The client's `enableRetry`: false sends the PUT once. */
  enableRetry: boolean;
  /**
   * The client's plain-HTTP policy, the one its base URL is checked with: true
   * when an `http:` URL to this host may be dialled.
   */
  allowsPlainHttp: (url: URL) => boolean;
  /** The backoff base between PUT attempts, in ms. A test seam; the client leaves it at the retry policy's. */
  retryBaseDelayMs?: number;
  /**
   * Whether the runtime is a server one (Node, Bun, Deno), which frames a
   * stream body with its Content-Length and sends the SDK's User-Agent. A
   * browser does neither. A test seam; detected otherwise.
   */
  serverRuntime?: boolean;
}

const DEFAULT_STORAGE_HOP: StorageHopSettings = {
  userAgent: "fizzy-sdk-ts",
  enableRetry: true,
  allowsPlainHttp: (url) => isLocalhost(url.hostname),
};

/** The property createFizzyClient sets its storage-hop settings under, on the raw client. */
export const STORAGE_HOP = "__storageHop";

/** The statuses a PUT is resent on, besides a network error. */
const RESEND_ON: ReadonlySet<number> = new Set([429, 502, 503, 504]);

/** Headers of the create's answer the hop sets itself or the platform owns. */
const HOP_OWNED_HEADERS: ReadonlySet<string> = new Set(["host", "content-length", "transfer-encoding", "connection"]);

/** A source resolved to what the hash and each PUT attempt need. */
interface ResolvedSource {
  byteSize: number;
  name?: string;
  type?: string;
  /** The source's Content-MD5, read once before the create. */
  digest: (signal?: AbortSignal) => Promise<string>;
  /**
   * A stream factory, opened again per attempt; absent for a body the
   * platform sends whole. Its first call after the hash hands back the
   * opening probed before the create.
   */
  open?: () => ReadableStream<Uint8Array>;
  /** Cancels a probed opening no PUT took (the create failed, say). */
  release?: () => void;
  /** The body sent whole on every attempt. */
  whole?: Uint8Array<ArrayBuffer> | Blob;
}

/** A usage error: the caller's to fix, raised before the request it concerns. */
function usage(message: string): FizzyError {
  return new FizzyError("usage", message);
}

function isBlob(value: unknown): value is Blob {
  return typeof Blob !== "undefined" && value instanceof Blob;
}

function isReadableStream(value: unknown): value is ReadableStream {
  return typeof ReadableStream !== "undefined" && value instanceof ReadableStream;
}

const ONE_SHOT_HINT = "Pass { stream: () => openStream(), size } so the file can be read once to hash it and again to send it.";

function resolveSource(source: UploadSource, serverRuntime: boolean): ResolvedSource {
  if (source instanceof Uint8Array) {
    // A private copy: the hash and every attempt read the same bytes, whatever
    // the caller does with its array meanwhile.
    const bytes = new Uint8Array(source);
    return { byteSize: bytes.byteLength, digest: () => contentMD5(bytes), whole: bytes };
  }
  if (source instanceof ArrayBuffer) {
    const bytes = new Uint8Array(source.slice(0));
    return { byteSize: bytes.byteLength, digest: () => contentMD5(bytes), whole: bytes };
  }
  if (isBlob(source)) {
    const name = (source as Partial<File>).name;
    return {
      byteSize: source.size,
      digest: (signal?: AbortSignal) => blobContentMD5(source, signal),
      whole: source,
      ...(typeof name === "string" && name !== "" ? { name } : {}),
      ...(source.type ? { type: source.type } : {}),
    };
  }
  if (isReadableStream(source)) {
    throw new FizzyError("usage", "uploads.upload can't read a ReadableStream twice, and must: to hash it before the create, then to send it", { hint: ONE_SHOT_HINT });
  }
  if (typeof source === "object" && source !== null && "stream" in source) {
    const { stream, size } = source as { stream: unknown; size?: unknown };
    if (isReadableStream(stream)) {
      throw new FizzyError("usage", "uploads.upload can't read a one-shot { stream } twice, and must: to hash it before the create, then to send it", { hint: ONE_SHOT_HINT });
    }
    if (typeof stream !== "function") {
      throw usage("uploads.upload needs { stream, size } whose stream is a function opening a ReadableStream");
    }
    if (typeof size !== "number" || !Number.isSafeInteger(size) || size < 0) {
      throw usage("uploads.upload needs a stream's exact size: pass { stream, size } with a non-negative integer size");
    }
    if (!serverRuntime) {
      // A browser's fetch drops a script's Content-Length, and Chromium
      // refuses a streaming body over HTTP/1.x, so the storage service would
      // never get the length it requires.
      throw new FizzyError("usage", "uploads.upload can't send a stream with its Content-Length in a browser", {
        hint: "Pass a Blob, a File or the bytes: the browser sends those with their length.",
      });
    }
    const open = () => {
      let opened: unknown;
      try {
        opened = (stream as () => unknown)();
      } catch {
        // Whatever the function threw, a FizzyError too: fixed text.
        throw usage("uploads.upload's { stream } function failed when called");
      }
      if (!isReadableStream(opened)) {
        throw usage("uploads.upload's { stream } function returned something other than a ReadableStream");
      }
      return opened as ReadableStream<Uint8Array>;
    };
    // The factory is opened twice before the create: once to hash, and once
    // more, kept for the first PUT, so a factory that can open only once is
    // refused before a blob is staged.
    let first: ReadableStream<Uint8Array> | undefined;
    let probed: ReadableStream<Uint8Array> | undefined;
    const digest = async (signal?: AbortSignal) => {
      first = open();
      const md5 = await sizedStreamContentMD5(first, size, signal);
      let second: ReadableStream<Uint8Array>;
      try {
        // An abort during the hash's last read opens nothing more.
        if (signal?.aborted) throw signal.reason;
        second = open();
      } catch (error) {
        if (signal?.aborted) throw signal.reason;
        throw new FizzyError("usage", "uploads.upload's { stream } function failed when opened a second time", { hint: ONE_SHOT_HINT });
      }
      if (second === first || second.locked) {
        throw new FizzyError("usage", "uploads.upload's { stream } function handed back a stream already read", { hint: ONE_SHOT_HINT });
      }
      probed = size === 0 ? await atItsEnd(second, signal) : await primed(second, signal);
      return md5;
    };
    const openForPut = () => {
      const kept = probed;
      probed = undefined;
      return kept ?? open();
    };
    const release = () => {
      const kept = probed;
      probed = undefined;
      void kept?.cancel().catch(() => {});
    };
    return { byteSize: size, digest, open: openForPut, release };
  }
  throw usage("uploads.upload takes a Uint8Array, an ArrayBuffer, a Blob or File, or { stream, size }");
}

/**
 * A second opening, proven to yield bytes before the create: its first
 * nonempty chunk is read (and copied, since a producer may reuse its buffer)
 * and handed back ahead of the rest. One already at its end, like a factory
 * that returns a drained stream, is refused.
 */
/**
 * An empty upload's second opening, proven empty before the create: read to
 * its first nonempty chunk or its end (empty chunks skipped). Any byte, or a
 * failed read, is refused (usage) before a blob is staged; the first PUT then
 * sends an empty stream in its place.
 */
/**
 * One read of the caller's stream before the create: the caller's abort
 * raises its reason, and any other failure (whatever the stream threw, a
 * FizzyError too) is fixed text.
 */
async function readSource(
  reader: ReadableStreamDefaultReader<Uint8Array>,
  signal: AbortSignal | undefined,
): Promise<Awaited<ReturnType<ReadableStreamDefaultReader<Uint8Array>["read"]>>> {
  try {
    return await readUnlessAborted(reader, signal);
  } catch {
    if (signal?.aborted) throw signal.reason;
    throw usage(STREAM_FAILED);
  }
}

async function atItsEnd(stream: ReadableStream<Uint8Array>, signal?: AbortSignal): Promise<ReadableStream<Uint8Array>> {
  const reader = stream.getReader();
  let refusal: FizzyError | undefined;
  try {
    for (;;) {
      const { done, value } = await readSource(reader, signal);
      if (done) break;
      if (!(value instanceof Uint8Array)) {
        refusal = usage("uploads.upload's stream yielded a chunk that is not a Uint8Array");
        break;
      }
      if (value.byteLength > 0) {
        refusal = usage("uploads.upload's stream yielded bytes when opened again, though its size is 0; each opening must yield the same file");
        break;
      }
    }
  } catch (error) {
    // readSource raised the signal's reason or fixed text.
    if (signal?.aborted) {
      reader.releaseLock();
      throw signal.reason;
    }
    refusal = error instanceof FizzyError ? error : usage(STREAM_FAILED);
  }
  try {
    // The refusal stands whatever the cancel does.
    if (refusal) void reader.cancel().catch(() => {});
  } catch {
    // ignored
  } finally {
    // Never left locked to a reader nobody holds.
    reader.releaseLock();
  }
  if (refusal) throw refusal;
  return new ReadableStream<Uint8Array>({ start: (controller) => controller.close() });
}

async function primed(stream: ReadableStream<Uint8Array>, signal?: AbortSignal): Promise<ReadableStream<Uint8Array>> {
  const reader = stream.getReader();
  let first: Uint8Array;
  try {
    for (;;) {
      const { done, value } = await readSource(reader, signal);
      if (done) {
        throw new FizzyError("usage", "uploads.upload's { stream } function handed back a stream with nothing left to read", { hint: ONE_SHOT_HINT });
      }
      if (!(value instanceof Uint8Array)) throw usage("uploads.upload's stream yielded a chunk that is not a Uint8Array");
      if (value.byteLength > 0) {
        first = new Uint8Array(value);
        break;
      }
    }
  } catch (error) {
    try {
      void reader.cancel().catch(() => {});
    } catch {
      // ignored
    } finally {
      reader.releaseLock();
    }
    if (signal?.aborted) throw signal.reason;
    // readSource's fixed text, or this probe's own refusal.
    throw error instanceof FizzyError ? error : usage(STREAM_FAILED);
  }
  let pending: Uint8Array | undefined = first;
  return new ReadableStream<Uint8Array>({
    async pull(controller) {
      if (pending) {
        controller.enqueue(pending);
        pending = undefined;
        return;
      }
      const { done, value } = await reader.read();
      // Copied as read, before the producer is asked for more: it may reuse the buffer.
      if (done) controller.close();
      else controller.enqueue(value instanceof Uint8Array ? new Uint8Array(value) : value);
    },
    cancel(reason) {
      return reader.cancel(reason);
    },
  }, { highWaterMark: 0 });
}

/**
 * A stream factory's first opening, hashed: it must yield exactly `size`
 * bytes, or the create would stage a blob of the wrong size (usage, before
 * the create).
 */
async function sizedStreamContentMD5(stream: ReadableStream<Uint8Array>, size: number, signal?: AbortSignal): Promise<string> {
  const hash = await createMd5();
  const reader = stream.getReader();
  let read = 0;
  try {
    for (;;) {
      const { done, value } = await readSource(reader, signal);
      if (done) break;
      if (!(value instanceof Uint8Array)) {
        throw usage("uploads.upload's stream yielded a chunk that is not a Uint8Array");
      }
      read += value.byteLength;
      if (read > size) throw usage(`uploads.upload's stream yielded more than the ${size} bytes its size says`);
      hash.update(value);
    }
  } catch (error) {
    void reader.cancel(error).catch(() => {});
    throw error;
  } finally {
    reader.releaseLock();
  }
  if (read !== size) throw usage(`uploads.upload's stream yielded ${read} bytes, not the ${size} its size says`);
  return base64(hash.digest());
}

/** The create's answer, checked: everything the PUT and the result need. */
interface CheckedAnswer {
  signedId: string;
  attachableSgid: string;
  url: string;
  headers: [string, string][];
  filename?: string;
  contentType?: string;
  byteSize?: number;
}

function nonEmptyString(value: unknown): value is string {
  return typeof value === "string" && value !== "";
}

/** Refuses, as api_error before any PUT, an answer the PUT can't be made from. */
function checkAnswer(created: unknown): CheckedAnswer {
  if (typeof created !== "object" || created === null || Array.isArray(created)) {
    throw Errors.apiError("CreateDirectUpload answered without a direct upload object");
  }
  const answer = created as Record<string, unknown>;
  if (!nonEmptyString(answer.signed_id)) {
    throw Errors.apiError("CreateDirectUpload answered without a signed_id");
  }
  if (!nonEmptyString(answer.attachable_sgid)) {
    throw Errors.apiError("CreateDirectUpload answered without an attachable_sgid");
  }
  const direct = answer.direct_upload;
  if (typeof direct !== "object" || direct === null || Array.isArray(direct)) {
    throw Errors.apiError("CreateDirectUpload answered without a direct_upload");
  }
  const { url, headers } = direct as Record<string, unknown>;
  if (!nonEmptyString(url)) {
    throw Errors.apiError("CreateDirectUpload answered without a direct_upload.url");
  }
  const sent: [string, string][] = [];
  if (headers !== undefined && headers !== null) {
    if (typeof headers !== "object" || Array.isArray(headers)) {
      throw Errors.apiError("CreateDirectUpload answered direct_upload.headers that are not an object");
    }
    for (const [name, value] of Object.entries(headers)) {
      if (typeof value !== "string") {
        throw Errors.apiError("CreateDirectUpload answered a direct_upload header that is not a string");
      }
      if (!HOP_OWNED_HEADERS.has(name.toLowerCase())) sent.push([name, value]);
    }
  }
  return {
    signedId: answer.signed_id,
    attachableSgid: answer.attachable_sgid,
    url,
    headers: sent,
    ...(nonEmptyString(answer.filename) ? { filename: answer.filename } : {}),
    ...(nonEmptyString(answer.content_type) ? { contentType: answer.content_type } : {}),
    ...(typeof answer.byte_size === "number" && Number.isSafeInteger(answer.byte_size) && answer.byte_size >= 0
      ? { byteSize: answer.byte_size }
      : {}),
  };
}

/**
 * Where the PUT may go: an absolute URL with no userinfo, on https, or on http
 * only where the client's plain-HTTP policy allows that host. Each refusal is
 * usage naming direct_upload.url and at most its origin: the path and query
 * are the credential.
 */
function storageTarget(raw: string, allowsPlainHttp: (url: URL) => boolean): URL {
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    // Never chained: the parser's error keeps its input.
    throw usage("direct_upload.url is not an absolute URL");
  }
  if (url.protocol !== "https:" && url.protocol !== "http:") {
    throw usage(`direct_upload.url must use HTTPS, not ${url.protocol}`);
  }
  if (url.username !== "" || url.password !== "") {
    throw usage(`direct_upload.url carries a userinfo, which is never sent: ${url.origin}`);
  }
  if (url.protocol === "http:" && !allowsPlainHttp(url)) {
    throw new FizzyError("usage", `direct_upload.url must use HTTPS: ${url.origin}`, {
      hint: "Plain HTTP would send the file and its signed URL in the clear. Configure the storage service to answer an https URL.",
    });
  }
  return url;
}

/** Whether the runtime is a server one (Node, Bun, Deno), where a stream body keeps its Content-Length and the PUT carries the SDK's User-Agent. */
function isServerRuntime(): boolean {
  return typeof (globalThis as { process?: { versions?: { node?: string } } }).process?.versions?.node === "string";
}

/** A fresh abort-shaped cause (fixed text, no URL), or undefined when the failure was no abort. */
function abortSentinel(err: unknown): Error | undefined {
  if (err instanceof DOMException && (err.name === "AbortError" || err.name === "TimeoutError")) {
    return new DOMException("The operation was aborted", err.name);
  }
  return undefined;
}

/** The wait a resend's answer asks for: its Retry-After, in seconds or as a date, at any resent status. */
function retryAfterMs(response: Response): number | undefined {
  const value = response.headers.get("Retry-After");
  if (value === null) return undefined;
  const trimmed = value.trim();
  if (/^\d+$/.test(trimmed)) return Number(trimmed) * 1000;
  const date = Date.parse(trimmed);
  return Number.isNaN(date) ? undefined : Math.max(0, date - Date.now());
}

/**
 * The error for a PUT the storage service refused: the client's usual status
 * mapping, read from the status and headers alone. The storage service's body
 * is never read into it: an S3 error document can echo the signed request.
 */
async function storageError(response: Response, origin: string): Promise<FizzyError> {
  const status = response.status;
  const headers = new Headers();
  for (const name of ["Retry-After", "X-Request-Id"]) {
    const value = response.headers.get(name);
    if (value !== null) headers.set(name, value);
  }
  const mapped = await errorFromResponse(new Response(null, { status, headers }), headers.get("X-Request-Id") ?? undefined);
  const hint = mapped.hint ?? (UPLOAD_HINTS as Record<number, string>)[status];
  return new FizzyError(mapped.code, `The storage service at ${origin} answered the upload with ${status}`, {
    httpStatus: status,
    retryable: mapped.retryable,
    ...(mapped.retryAfter !== undefined ? { retryAfter: mapped.retryAfter } : {}),
    ...(mapped.requestId !== undefined ? { requestId: mapped.requestId } : {}),
    ...(hint !== undefined ? { hint } : {}),
  });
}

/** Records why a stream body failed, so the hop surfaces that and never retries it. */
interface StreamState {
  failure?: unknown;
  /**
   * Set once the body has yielded exactly its size and its MD5 matched, just
   * before its last bytes are handed to the platform: only then can a 2xx
   * mean the storage service has the file that was hashed.
   */
  verified?: boolean;
  /** Settles when the body is verified, fails, or is cancelled. */
  settled: Promise<void>;
  settle: () => void;
}

function streamState(): StreamState {
  let settle!: () => void;
  const settled = new Promise<void>((resolve) => (settle = resolve));
  return { settled, settle };
}

/**
 * One attempt's body from a stream factory. It checks, as the bytes go out,
 * that the stream yields exactly `size` bytes hashing to `md5`, and holds the
 * last chunk back until that is known: a stream that changed since it was
 * hashed fails before the storage service has the whole body, so a Content-MD5
 * that no longer names the bytes is never what saves the file.
 */
const STREAM_FAILED = "uploads.upload's stream failed while the file was read";

function checkedStream(
  open: () => ReadableStream<Uint8Array>,
  size: number,
  md5: string,
  hasher: { update(data: Uint8Array): unknown; digest(): Uint8Array },
  state: StreamState,
  progress: (sent: number) => void,
): ReadableStream<Uint8Array> {
  let reader: ReadableStreamDefaultReader<Uint8Array>;
  let held: Uint8Array | undefined;
  let read = 0;
  let sent = 0;
  const fail = (controller: ReadableStreamDefaultController<Uint8Array>, error: unknown) => {
    // Fixed text only, never the caller's or the platform's error: one raised
    // while a PUT runs could quote its request.
    state.failure = error instanceof FizzyError ? error : usage(STREAM_FAILED);
    state.settle();
    controller.error(error);
    void reader?.cancel(error).catch(() => {});
  };
  return new ReadableStream<Uint8Array>({
    start(controller) {
      try {
        reader = open().getReader();
      } catch (error) {
        fail(controller, error instanceof FizzyError ? error : usage("uploads.upload's { stream } function failed when opened to resend the file"));
      }
    },
    async pull(controller) {
      for (;;) {
        let chunk: Awaited<ReturnType<ReadableStreamDefaultReader<Uint8Array>["read"]>>;
        try {
          chunk = await reader.read();
        } catch {
          // Whatever the stream threw, a FizzyError too: fixed text.
          return fail(controller, usage(STREAM_FAILED));
        }
        if (chunk.done) {
          if (read !== size) {
            return fail(controller, usage(`uploads.upload's stream yielded ${read} bytes, not the ${size} its size says`));
          }
          if (base64(hasher.digest()) !== md5) {
            return fail(controller, usage("uploads.upload's stream yielded other bytes than it did when hashed; each opening must yield the same file"));
          }
          // Marked before the last bytes go: a 2xx can't be for a body that fails after this.
          state.verified = true;
          state.settle();
          if (held) {
            controller.enqueue(held);
            sent += held.byteLength;
            progress(sent);
          }
          controller.close();
          return;
        }
        const value: unknown = chunk.value;
        if (!(value instanceof Uint8Array)) {
          return fail(controller, usage("uploads.upload's stream yielded a chunk that is not a Uint8Array"));
        }
        if (value.byteLength === 0) continue;
        read += value.byteLength;
        if (read > size) {
          return fail(controller, usage(`uploads.upload's stream yielded more than the ${size} bytes its size says`));
        }
        // A copy, hashed as it is sent: the stream can't change a chunk after it is counted.
        // new Uint8Array, not slice(): a Node Buffer's slice() shares the producer's memory.
        const copy = new Uint8Array(value);
        hasher.update(copy);
        const out = held;
        held = copy;
        if (out) {
          controller.enqueue(out);
          sent += out.byteLength;
          progress(sent);
          return;
        }
      }
    },
    cancel(reason) {
      state.settle();
      return reader?.cancel(reason);
    },
  });
}

/** The promise, or the signal's reason once it aborts. */
function settledUnlessAborted(promise: Promise<void>, signal: AbortSignal | undefined): Promise<void> {
  if (!signal) return promise;
  if (signal.aborted) return Promise.reject(signal.reason);
  return new Promise<void>((resolve, reject) => {
    const aborted = () => reject(signal.reason);
    signal.addEventListener("abort", aborted, { once: true });
    void promise.then(() => {
      signal.removeEventListener("abort", aborted);
      resolve();
    });
  });
}

/** UploadsService with the one-call `upload` composite over the generated CreateDirectUpload. */
export class UploadsService extends GeneratedUploadsService {
  private readonly storageHop: StorageHopSettings;

  constructor(
    client: RawClient,
    hooks?: FizzyHooks,
    fetchPage?: (url: string, requestOptions?: RequestOptions, operation?: OperationInfo) => Promise<Response>,
    baseUrl?: string,
    storageHop?: Partial<StorageHopSettings>,
  ) {
    super(client, hooks, fetchPage, baseUrl);
    const fromClient = (client as unknown as Record<string, unknown>)[STORAGE_HOP] as StorageHopSettings | undefined;
    this.storageHop = { ...DEFAULT_STORAGE_HOP, ...fromClient, ...storageHop };
  }

  /**
   * Uploads a file in one call: hashes it, makes the CreateDirectUpload, then
   * PUTs its bytes to the `direct_upload.url` the create answered.
   *
   * The create is a generated call: it carries the caller's request options,
   * auth and hooks as any other, under its own retry policy. The PUT is not an
   * API request: it carries no credential, no caller header, and goes on the
   * platform fetch, never the client's `fetch` or executor. It follows no
   * redirect, and is resent from byte zero, with the same headers, on a
   * network error or a 429, 502, 503 or 504, under the client's retry setting
   * (Retry-After honoured). The caller's signal cancels either request. The
   * PUT has no timeout of its own: a large file takes as long as it takes.
   *
   * When the PUT fails, the blob the create made is left for Active Storage
   * to purge as unattached; start a new upload. Its URL expires, after a
   * lifetime the server sets.
   *
   * @param source - Bytes, an ArrayBuffer, a Blob or File, or `{ stream: () => ReadableStream, size }`
   * @param options - `filename` (required unless `source` is a File), `contentType`, `onProgress`
   * @param requestOptions - Per-call request options for the create. Only their signal reaches the PUT.
   * @returns The uploaded file: its `signedId` and `attachableSgid`, and `richTextTag`
   * @throws {FizzyError} `usage` before any request for a missing filename, a one-shot or
   *   size-less stream; `api_error` before the PUT for a create answer without a
   *   signed_id, attachable_sgid or direct_upload.url; `usage` before the PUT for a
   *   direct_upload.url that isn't https (or allowed plain http) or carries a
   *   userinfo; `api_error` for a redirected PUT; the status's usual code for a
   *   refused one, with a hint for 403, 404 and 422.
   *
   * @example
   * ```ts
   * const file = await client.uploads.upload(await openAsBlob("logo.png"), { filename: "logo.png" });
   * await client.comments.create(cardNumber, { body: file.richTextTag("The new logo") });
   * ```
   */
  async upload(source: UploadSource, options: UploadOptions = {}, requestOptions?: RequestOptions): Promise<UploadedFile> {
    // The call's options as they stand now: a caller editing them while the
    // file is hashed changes nothing either request sends.
    const call = snapshotRequestOptions(requestOptions);
    const signal = call?.signal ?? undefined;
    // An abort already given stops the upload before the source is touched (an ArrayBuffer is not even copied).
    if (signal?.aborted) throw signal.reason;
    const resolved = resolveSource(source, this.serverRuntime());
    const filename = options.filename ?? resolved.name;
    if (typeof filename !== "string" || filename === "") {
      throw usage("uploads.upload needs a filename for bytes, a Blob or a stream");
    }
    const contentType =
      (options.contentType || undefined) ?? resolved.type ?? contentTypeForFilename(filename) ?? "application/octet-stream";
    const byteSize = resolved.byteSize;

    // Active Storage requires the checksum at create, so the file is read
    // before anything is sent or staged.
    let answer: CheckedAnswer;
    try {
      let checksum: string;
      try {
        checksum = await resolved.digest(signal);
      } catch (error) {
        // The caller's abort, as its reason, as during either request.
        if (signal?.aborted) throw signal.reason;
        // The source's own failure, as fixed text, like every error the upload raises.
        throw error instanceof FizzyError ? error : usage(STREAM_FAILED);
      }
      // An abort during a hash that finished anyway (an empty Blob reads nothing) stops it before the create.
      if (signal?.aborted) throw signal.reason;
      let created: unknown;
      try {
        created = await this.createDirect(
          { blob: { filename, content_type: contentType, byte_size: byteSize, checksum } },
          call,
        );
      } catch (error) {
        // A success body that isn't JSON fails to decode with an error that
        // quotes it, signed URL and all: that becomes fixed text, never
        // chained. Every other failure is the client's own, as for any call.
        // (BaseService.request already turns one into fixed text for the hooks
        // too; this keeps the composite safe over a service that doesn't.)
        if (error instanceof SyntaxError) {
          throw Errors.apiError("CreateDirectUpload answered a body that isn't JSON");
        }
        throw error;
      }
      answer = checkAnswer(created);
      const url = storageTarget(answer.url, this.storageHop.allowsPlainHttp);
      await this.putToStorage(url, answer.headers, resolved, checksum, options.onProgress, call?.signal ?? undefined);
    } finally {
      resolved.release?.();
    }

    return new UploadedFile(
      answer.signedId,
      answer.attachableSgid,
      answer.filename ?? filename,
      answer.contentType ?? contentType,
      answer.byteSize ?? byteSize,
    );
  }

  private serverRuntime(): boolean {
    return this.storageHop.serverRuntime ?? isServerRuntime();
  }

  /** The storage hop: the PUT, its resends, and its answer's mapping. */
  private async putToStorage(
    url: URL,
    answeredHeaders: [string, string][],
    resolved: ResolvedSource,
    md5: string,
    onProgress: UploadOptions["onProgress"],
    signal: AbortSignal | undefined,
  ): Promise<void> {
    const { userAgent, enableRetry, retryBaseDelayMs } = this.storageHop;
    const origin = url.origin;
    const total = resolved.byteSize;
    const report = (sent: number) => {
      try {
        onProgress?.(sent, total);
      } catch {
        // A progress callback never fails the upload.
      }
    };
    const headers = new Headers();
    try {
      for (const [name, value] of answeredHeaders) headers.set(name, value);
    } catch {
      // Never chained: the platform's error names the header and its value.
      throw Errors.apiError("CreateDirectUpload answered a direct_upload header that can't be sent");
    }
    headers.set("Content-Length", String(total));
    // Outside a browser only: a browser that honours a script's User-Agent
    // would make it a CORS preflight header, which a storage bucket's CORS
    // rules (Active Storage's guide allows Content-Type, Content-MD5 and
    // Content-Disposition) refuse.
    if (this.serverRuntime()) headers.set("User-Agent", userAgent);

    const policy = { ...DEFAULT_RETRY_CONFIG, ...(retryBaseDelayMs !== undefined ? { baseDelayMs: retryBaseDelayMs } : {}) };
    const maxAttempts = enableRetry ? policy.maxAttempts : 1;
    let lastSent = -1;

    for (let attempt = 0; ; attempt++) {
      if (attempt > 0 && lastSent !== 0) report(0);
      lastSent = 0;
      const state = streamState();
      const body = resolved.open
        ? checkedStream(resolved.open, total, md5, await createMd5(), state, (sent) => {
            lastSent = sent;
            report(sent);
          })
        : resolved.whole!;
      const request = new Request(url.href, {
        method: "PUT",
        headers: new Headers(headers),
        body,
        // No ambient credential (a browser's cookies on a same-origin URL),
        // and no destination the storage host picks.
        credentials: "omit",
        redirect: "manual",
        ...(signal ? { signal } : {}),
        ...(resolved.open ? { duplex: "half" } : {}),
      } as RequestInit);

      let response: Response;
      try {
        // The platform fetch, called as a method of its global, resolved per
        // attempt: never the client's `fetch` or executor, where an app adds credentials.
        response = await globalThis.fetch(request);
      } catch (error) {
        if (signal?.aborted) throw signal.reason;
        // The stream's own failure (it changed, or the caller's stream threw)
        // is the caller's to fix: never resent.
        if ("failure" in state) throw state.failure;
        if (attempt + 1 < maxAttempts) {
          await sleepUnlessAborted(calculateBackoffDelay(policy, attempt), signal);
          continue;
        }
        // Never chained: the platform's error can render the URL.
        throw Errors.network(`The upload to ${origin} failed before the storage service answered`, abortSentinel(error));
      }

      const status = response.status;
      void response.body?.cancel().catch(() => {});
      if (resolved.open && !state.verified) {
        // An answer that came before the body was through. A 2xx is only
        // success for the bytes that were hashed, so wait for the body's own
        // outcome; whatever the answer, a refused body is never resent.
        if (response.ok) await settledUnlessAborted(state.settled, signal);
        if ("failure" in state) throw state.failure;
        if (response.ok && !state.verified) {
          throw new FizzyError(
            "api_error",
            `The storage service at ${origin} answered the upload with ${status} before it had the whole file`,
            { httpStatus: status, hint: "Start a new upload." },
          );
        }
      }
      if (response.type === "opaqueredirect" || (status >= 300 && status < 400)) {
        // Location is never dialled: the storage host doesn't choose a further destination for the bytes.
        throw new FizzyError("api_error", `The storage service at ${origin} answered the upload with a redirect, which is not followed`, {
          ...(status !== 0 ? { httpStatus: status } : {}),
          hint: "Start a new upload; the bytes go only to the URL the create answered.",
        });
      }
      if (response.ok) {
        if (lastSent !== total || total === 0) report(total);
        return;
      }
      if (RESEND_ON.has(status) && attempt + 1 < maxAttempts) {
        await sleepUnlessAborted(retryAfterMs(response) ?? calculateBackoffDelay(policy, attempt), signal);
        continue;
      }
      throw await storageError(response, origin);
    }
  }
}
