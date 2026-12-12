/**
 * The storage hop's bounds (README "Uploads"): uploads.upload's PUT is bounded
 * wherever no bytes move, never as a whole, so a large file on a slow link
 * still goes. Go's storage_stall.go is the reference; this is its port to the
 * platform fetch.
 *
 * Where the runtime's fetch is Node's (undici), each attempt goes through a
 * dispatcher that wraps the one fetch would use anyway (the global one: its
 * pool, its proxy) and watches the request's own transport events: the
 * connection made (onConnect / onRequestStart), each body chunk written to
 * the socket (onBodySent, which undici calls as soon as it has written the
 * chunk, before it waits for the socket to drain), the body done
 * (onRequestSent) and the answer (onHeaders / onResponseStart). A watchdog
 * armed before the attempt starts fails it when none of those comes for the
 * stall bound.
 *
 * Time spent reading the caller's source is not counted while the transport
 * waits on it. The dispatcher also wraps the body undici iterates, so it sees
 * undici ask for each chunk: undici asks for the next only once the socket
 * took the last (its write returned true, or the socket drained), on HTTP/1
 * and HTTP/2 alike. From a chunk handed over until undici asks again, the
 * transport holds our bytes, and the clock runs even while a read of the
 * source is pending, as one is when the platform reads ahead of undici
 * (fetch's copy of a Request pipes the body through a TransformStream, and
 * Node 22 and 24's fetch tees it). Once the
 * answer's status has come the watchdog stops: the status is the upload's
 * result, and its body is never read.
 *
 * Where the global fetch isn't Node's own (an app's own fetch, an npm undici's,
 * an interceptor such as MSW), it is called as it is, with no dispatcher: the
 * SDK can't know which one it would use. The body stream's pulls then stand
 * in for the transport's progress, and the stream's end for the body sent.
 * They run a chunk or two ahead of the socket. The same holds where a fetch
 * drops the dispatcher it was given.
 *
 * Browsers, Bun and Deno have no such dispatcher, and the body can't be
 * watched there without changing how the platform frames it, so the hop runs
 * there on the platform's own bounds only (README "Uploads").
 *
 * A download's hop 2 (download.ts, README "Downloads") is a GET through the
 * same route, with the same watchdog in download mode: past the answer's
 * status it reads the body, and its clock runs only while the caller reads
 * (hold, readStarted). A GET has no body to frame, so where no dispatcher can
 * be handed over it is still watched, by its signal and the body's reads.
 */

/** How long the PUT may go with no bytes moving before it fails: two minutes. */
export const STORAGE_STALL_TIMEOUT_MS = 2 * 60 * 1000;

/** The largest body chunk handed to the transport, so each one it takes is progress. */
export const STORAGE_CHUNK_BYTES = 64 * 1024;

/** A monotonic clock, so a step of the wall clock neither fails a progressing attempt nor extends a stall. */
const now = (): number => performance.now();

/**
 * The phases an attempt goes through, in order; a stall names the one it was
 * in. Only a download's hop 2 reaches Receiving: an upload's watchdog stops
 * at the answer's status.
 */
export const StoragePhase = { Connecting: 0, Sending: 1, Awaiting: 2, Receiving: 3 } as const;
export type StoragePhase = (typeof StoragePhase)[keyof typeof StoragePhase];

const PHASE_NAMES = [
  "connecting to the storage service",
  "sending the file",
  "waiting for the storage service to answer",
  "reading the storage service's answer",
] as const;

/** The phases of a download's hop 2 as an error names them: a GET sends no file. */
const DOWNLOAD_PHASE_NAMES = [
  "connecting to the storage service",
  "sending the request",
  "waiting for the storage service to answer",
  "reading the file from the storage service",
] as const;

/**
 * A storage hop's attempt that ran out of time: the watchdog's stall, or a
 * transport bound of the platform's own (undici's connect timeout). A
 * TimeoutError, never an AbortError: the caller cancelled nothing. Its
 * message renders no URL.
 */
export class StorageTimeoutError extends Error {
  override readonly name = "TimeoutError";
  readonly phase: string;

  constructor(phase: StoragePhase, stalledForMs?: number, download = false) {
    const named = (download ? DOWNLOAD_PHASE_NAMES : PHASE_NAMES)[phase];
    super(stalledForMs === undefined ? `timed out while ${named}` : `stalled: no bytes moved for ${seconds(stalledForMs)} while ${named}`);
    this.phase = named;
  }
}

function seconds(ms: number): string {
  return ms % 60000 === 0 ? `${ms / 60000} minute${ms === 60000 ? "" : "s"}` : `${ms / 1000} s`;
}

/** The error codes of undici's (and the OS's) own timeouts, named like a stall. */
const PLATFORM_TIMEOUTS: ReadonlySet<string> = new Set([
  "UND_ERR_CONNECT_TIMEOUT",
  "UND_ERR_HEADERS_TIMEOUT",
  "UND_ERR_BODY_TIMEOUT",
  "ETIMEDOUT",
]);

/** Whether a fetch failure is a platform timeout: its cause chain carries one of PLATFORM_TIMEOUTS. */
export function isPlatformTimeout(error: unknown): boolean {
  let at: unknown = error;
  for (let depth = 0; at !== null && typeof at === "object" && depth < 4; depth++) {
    const code = (at as { code?: unknown }).code;
    if (typeof code === "string" && PLATFORM_TIMEOUTS.has(code)) return true;
    at = (at as { cause?: unknown }).cause;
  }
  return false;
}

/**
 * One attempt's watchdog. Armed at construction, before the request is made;
 * its signal is the request's: it aborts with the caller's reason when the
 * caller aborts, and with a StorageTimeoutError when no bytes have moved for
 * the bound. Progress re-arms it; reading the caller's source pauses it, and
 * resuming moves the deadline on by the time paused (it does not re-arm).
 */
export class StallWatchdog {
  /** The request's signal. */
  readonly signal: AbortSignal;
  /** The stall, once the watchdog fired. Set only while the caller's signal was live. */
  stalled?: StorageTimeoutError;
  phase: StoragePhase = StoragePhase.Connecting;

  private readonly controller = new AbortController();
  private deadline: number;
  private pausedAt?: number;
  private timer?: ReturnType<typeof setTimeout>;
  private stopped = false;
  private readonly onCallerAbort?: () => void;

  /** Whether the request reached the watched dispatcher; until it does, the body's pulls stand in for transport progress. */
  private dispatched = false;
  /** Whether the transport reports body chunks (onBodySent); until it does, the body's pulls stand in. */
  private transportCounts = false;
  /** Whether the dispatcher watches undici ask for each body chunk (the body it was given is an async iterable it wraps). */
  private bodyWatched = false;
  /** Whether undici has asked for a body chunk and not yet been handed one: only then does the transport wait on the source. */
  private wanted = false;
  /** Whether a read of the caller's source is pending. */
  private reading = false;

  constructor(
    private readonly limitMs: number,
    private readonly callerSignal?: AbortSignal,
    /** A download's hop 2 (download.ts): its phases are named for a GET, and it runs on past the answer's status. */
    private readonly download = false,
  ) {
    this.signal = this.controller.signal;
    this.deadline = now() + limitMs;
    if (callerSignal) {
      if (callerSignal.aborted) {
        this.controller.abort(callerSignal.reason);
      } else {
        this.onCallerAbort = () => this.controller.abort(callerSignal.reason);
        callerSignal.addEventListener("abort", this.onCallerAbort, { once: true });
      }
    }
    this.schedule(limitMs);
  }

  /** Whether the transport itself reported taking the body (onBodySent, onRequestSent), rather than the body's pulls standing in. */
  get measuredAtTransport(): boolean {
    return this.transportCounts;
  }

  /** The phase an error names: the furthest the attempt reached. */
  current(): StoragePhase {
    return this.phase;
  }

  /** A transport bound of the platform's own lapsing in the current phase, named as a stall is. */
  timeout(): StorageTimeoutError {
    return new StorageTimeoutError(this.phase, undefined, this.download);
  }

  /**
   * The answer's final status came. An upload's watchdog ends there: the
   * status is its result. A download's moves on to reading the body, held
   * until the caller reads it.
   */
  answered(): void {
    if (!this.download) return this.stop();
    this.enter(StoragePhase.Receiving);
    this.hold();
  }

  /**
   * The request is out of sight: no transport events will come (a fetch the
   * SDK hands no dispatcher), so the wait from here is the answer's.
   */
  awaitingAnswer(): void {
    this.enter(StoragePhase.Awaiting);
  }

  /**
   * Stops the clock, in any phase, until {@link readStarted}: a download's
   * caller isn't reading its body, and time between reads is the caller's.
   */
  hold(): void {
    if (this.pausedAt === undefined) this.pausedAt = now();
  }

  /** A read of a download's body starts: the clock runs again until the read ends. */
  readStarted(): void {
    this.resume();
  }

  /** Bytes of a download's body arrived. */
  received(): void {
    this.progress();
  }

  /** Ends the watchdog: the answer came, or the attempt is over. */
  stop(): void {
    this.stopped = true;
    if (this.timer !== undefined) clearTimeout(this.timer);
    this.timer = undefined;
    if (this.onCallerAbort) this.callerSignal?.removeEventListener("abort", this.onCallerAbort);
  }

  // Transport events (the watched dispatcher's handler).

  dispatch(): void {
    this.dispatched = true;
    // A read started before the request reached the dispatcher no longer
    // pauses: the transport is connecting, and waits on nothing of ours yet.
    this.resume();
  }

  /** The body undici iterates is watched: bodyRequested and bodyHanded will come. */
  watchBody(): void {
    this.bodyWatched = true;
  }

  /** undici asks for the next body chunk: the socket took the last one. */
  bodyRequested(): void {
    this.wanted = true;
    if (this.reading) this.pause();
  }

  /** A body chunk handed to undici: the transport holds it until it asks again. */
  bodyHanded(): void {
    this.wanted = false;
    this.resume();
  }

  connected(): void {
    this.enter(StoragePhase.Sending);
  }

  /**
   * A body chunk written to the socket. Not a sign the transport waits on
   * the source: undici reports it before it waits for the socket to drain.
   */
  bodySent(): void {
    this.transportCounts = true;
    this.progress();
  }

  requestSent(): void {
    this.transportCounts = true;
    this.enter(StoragePhase.Awaiting);
  }

  /** A provisional (1xx) answer: progress, not the answer. */
  informational(): void {
    this.progress();
  }

  // Body events (the body stream the SDK hands the platform).

  /**
   * A read of the caller's source starts: paused while undici waits for a
   * chunk, and never while it holds one. Until the request reaches the
   * dispatcher, every read pauses. Where the request reached it but its body
   * isn't watched, no read pauses: a slow source then counts against the
   * bound, which fails an attempt the source held up rather than leave one
   * the storage service holds up unbounded.
   */
  sourceReadStarted(): void {
    this.reading = true;
    if (!this.dispatched || (this.bodyWatched && this.wanted)) this.pause();
  }

  sourceReadEnded(): void {
    this.reading = false;
    this.resume();
  }

  /** A chunk handed to the platform. */
  enqueued(): void {
    if (this.transportCounts) return;
    // No transport events: the pull is the progress.
    if (!this.dispatched) this.enter(StoragePhase.Sending);
    this.progress();
  }

  /**
   * The body stream's end: the body sent, where the request never reached
   * the watched dispatcher. Where it did, the transport says so itself
   * (onRequestSent): undici reads a chunk or two ahead of connecting, so a
   * small body's stream ends before anything is sent.
   */
  bodyEnded(): void {
    if (!this.transportCounts && !this.dispatched) this.enter(StoragePhase.Awaiting);
  }

  private enter(phase: StoragePhase): void {
    if (phase > this.phase) this.phase = phase;
    this.progress();
  }

  private progress(): void {
    const at = now();
    this.deadline = at + this.limitMs;
    if (this.pausedAt !== undefined) this.pausedAt = at;
  }

  private pause(): void {
    // Once the body is sent, nothing of the source is read: the wait is the answer's.
    if (this.pausedAt === undefined && this.phase < StoragePhase.Awaiting) this.pausedAt = now();
  }

  private resume(): void {
    if (this.pausedAt === undefined) return;
    const at = now();
    this.deadline += at - this.pausedAt;
    this.pausedAt = undefined;
    if (this.timer === undefined && !this.stopped) this.schedule(Math.max(0, this.deadline - at));
  }

  private schedule(ms: number): void {
    this.timer = setTimeout(() => this.fire(), ms);
  }

  private fire(): void {
    this.timer = undefined;
    if (this.stopped) return;
    // Paused: resume() schedules the rest.
    if (this.pausedAt !== undefined) return;
    const left = this.deadline - now();
    if (left > 0) return this.schedule(left);
    // A caller's abort stays the caller's.
    if (this.callerSignal?.aborted) return;
    this.stalled = new StorageTimeoutError(this.phase, this.limitMs, this.download);
    this.stop();
    this.controller.abort(this.stalled);
  }
}

/** The part of an undici dispatcher fetch calls. */
export interface FetchDispatcher {
  dispatch(options: unknown, handler: object): boolean;
}

/**
 * Whether `fetch` is Node's own global fetch, told by its lazy loader of the
 * undici bundled in Node: the module path from Node 20.12 (through 26), the
 * loader's call before it (Node 20.0 to 20.11). Anything else is another
 * fetch, timed by its body's reads: the safe side for a Node this misses.
 */
export function isNodeFetch(fetch: unknown): boolean {
  if (typeof fetch !== "function") return false;
  const text = Function.prototype.toString.call(fetch);
  return text.includes("internal/deps/undici/undici") || text.includes("lazyUndici().fetch(input, init)");
}

/**
 * How the storage PUT is watched on this runtime. Undefined where it runs on
 * the platform's own bounds: outside Node (a browser, Bun, Deno), or where
 * Node's fetch goes through an undici MockAgent (an app's tests), whose body
 * matchers see the bytes the SDK hands fetch, as they did before. Otherwise
 * watched: through `dispatcher`, the global one Node's fetch would use, where
 * `fetch` is Node's own; and by the body's reads alone where it isn't (an
 * app's own fetch, an npm undici's, an interceptor such as MSW), which is
 * then called as it is, with no dispatcher of the SDK's choosing.
 */
export function storageRoute(fetch: unknown): { dispatcher?: FetchDispatcher } | undefined {
  const process = (globalThis as { process?: { versions?: Record<string, string | undefined> } }).process;
  const versions = process?.versions;
  const undici = versions?.undici;
  if (typeof undici !== "string" || versions?.bun !== undefined || "Deno" in globalThis) return undefined;
  // Node's fetch global is a stub that loads undici only when called, so a
  // process whose API calls went through an app's own transport hasn't loaded
  // it yet. Its interface globals (Headers, Request) load undici, which
  // installs the global dispatcher, on first access.
  void globalThis.Headers;
  // The slot is undici.globalDispatcher.1 through undici 7 (Node 24) and .2
  // from undici 8 (Node 26).
  const key = Symbol.for(Number.parseInt(undici, 10) >= 8 ? "undici.globalDispatcher.2" : "undici.globalDispatcher.1");
  const found = (globalThis as Record<symbol, (Partial<FetchDispatcher> & { isMockActive?: unknown }) | undefined>)[key];
  // A fetch hands a MockAgent the request's source (the bytes) only when the
  // dispatcher it uses says isMockActive; wrapped, or with the body chunked to
  // time its reads, the mock would see a stream. So an active mock here goes
  // unwatched whichever fetch reaches it (Node's own, or an app's wrapper of
  // it). An npm undici of another major leaves a wrapper here that hides the
  // flag, and there Node's fetch hands the mock a stream whether or not the
  // SDK wraps it.
  if (found?.isMockActive === true) return undefined;
  if (!isNodeFetch(fetch)) return {};
  return typeof found?.dispatch === "function" ? { dispatcher: found as FetchDispatcher } : {};
}

type HandlerMethod = (...args: unknown[]) => unknown;

/**
 * A dispatcher that sends through `inner` and reports the request's
 * transport events to `watchdog`. The handler is fetch's own, wrapped so
 * every other member reads through to it; it is called with fetch's handler
 * as `this`. A handler member fetch doesn't define stays undefined, so
 * undici still tells the two handler generations apart.
 */
export function watchedDispatcher(inner: FetchDispatcher, watchdog: StallWatchdog): FetchDispatcher {
  return {
    dispatch(options: unknown, handler: object): boolean {
      watchdog.dispatch();
      const watched = new Proxy(handler, {
        get(target, key) {
          const value = Reflect.get(target, key) as unknown;
          const call = typeof value === "function" ? (value as HandlerMethod) : undefined;
          switch (key) {
            case "onConnect":
            case "onRequestStart":
              return call && ((...args: unknown[]) => (watchdog.connected(), call.apply(target, args)));
            case "onBodySent":
              return (...args: unknown[]) => (watchdog.bodySent(), call?.apply(target, args));
            case "onRequestSent":
              return (...args: unknown[]) => (watchdog.requestSent(), call?.apply(target, args));
            case "onHeaders":
            case "onResponseStart":
              return call && ((...args: unknown[]) => {
                // onHeaders(status, ...) and onResponseStart(controller, status, ...).
                const status = key === "onHeaders" ? args[0] : args[1];
                if (typeof status === "number" && status < 200) watchdog.informational();
                else watchdog.answered();
                return call.apply(target, args);
              });
            case "onUpgrade":
            case "onRequestUpgrade":
              return call && ((...args: unknown[]) => (watchdog.stop(), call.apply(target, args)));
            default:
              return call ? call.bind(target) : value;
          }
        },
      });
      // The body undici iterates (fetch's async generator over the request's
      // stream), wrapped to see undici ask for each chunk. Any other body
      // goes as it is, unwatched.
      const body = (options as { body?: unknown } | null)?.body;
      const asyncIterable = typeof (body as { [Symbol.asyncIterator]?: unknown } | null)?.[Symbol.asyncIterator] === "function";
      if (asyncIterable) watchdog.watchBody();
      const sent = asyncIterable ? { ...(options as object), body: watchedBody(body as AsyncIterable<unknown>, watchdog) } : options;
      return inner.dispatch(sent, watched);
    },
  };
}

/**
 * The body undici writes, as it was, with the watchdog told when undici asks
 * for a chunk and when it is handed one. undici's writer asks for the next
 * chunk only once the socket took the last: its write returned true, or the
 * socket drained. Ending or failing early (undici's return() on an aborted
 * write) passes through to the body.
 */
async function* watchedBody(body: AsyncIterable<unknown>, watchdog: StallWatchdog): AsyncGenerator<unknown, void, undefined> {
  watchdog.bodyRequested();
  for await (const chunk of body) {
    watchdog.bodyHanded();
    yield chunk;
    watchdog.bodyRequested();
  }
}

/**
 * A whole body (bytes or a Blob) as a stream of chunks of at most
 * STORAGE_CHUNK_BYTES, so the transport takes it, and reports taking it, a
 * chunk at a time: handed over whole, undici writes it in one go and reports
 * nothing until the socket has drained all of it. A Blob's reads are the
 * caller's source and pause the watchdog. A Blob whose read fails fails the
 * body, as the platform's own read of it would: a network error, resent.
 */
export function chunkedBody(whole: Uint8Array | Blob, watchdog: StallWatchdog): ReadableStream<Uint8Array> {
  let pending: Uint8Array | undefined = whole instanceof Uint8Array ? whole : undefined;
  let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
  let at = 0;
  const blob = whole instanceof Uint8Array ? undefined : whole;
  const readBlob = async (): Promise<Uint8Array | undefined> => {
    if (typeof blob!.stream === "function") {
      reader ??= blob!.stream().getReader();
      for (;;) {
        const { done, value } = await reader.read();
        if (done) return undefined;
        if (value.byteLength > 0) return value;
      }
    }
    // A platform whose Blob has no stream(): read it in slices.
    if (at >= blob!.size) return undefined;
    const slice = new Uint8Array(await blob!.slice(at, at + STORAGE_CHUNK_BYTES).arrayBuffer());
    at += slice.byteLength;
    return slice.byteLength > 0 ? slice : undefined;
  };
  return new ReadableStream<Uint8Array>({
    async pull(controller) {
      if (pending === undefined || pending.byteLength === 0) {
        if (!blob) {
          controller.close();
          watchdog.bodyEnded();
          return;
        }
        watchdog.sourceReadStarted();
        try {
          pending = await readBlob();
        } finally {
          watchdog.sourceReadEnded();
        }
        if (pending === undefined) {
          controller.close();
          watchdog.bodyEnded();
          return;
        }
      }
      const chunk = pending.subarray(0, STORAGE_CHUNK_BYTES);
      pending = pending.subarray(chunk.byteLength);
      watchdog.enqueued();
      controller.enqueue(chunk);
    },
    cancel(reason) {
      return reader?.cancel(reason);
    },
  }, { highWaterMark: 0 });
}
