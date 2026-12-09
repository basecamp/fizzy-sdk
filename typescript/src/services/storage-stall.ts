/**
 * The storage hop's bounds (README "Uploads"): uploads.upload's PUT is bounded
 * wherever no bytes move, never as a whole, so a large file on a slow link
 * still goes. Go's storage_stall.go is the reference; this is its port to the
 * platform fetch.
 *
 * Where the runtime's fetch is Node's (undici), each attempt goes through a
 * dispatcher that wraps the one fetch would use anyway (the global one: its
 * pool, its proxy) and watches the request's own transport events: the
 * connection made (onConnect / onRequestStart), each body chunk handed to the
 * socket (onBodySent, which undici gates on the socket draining), the body
 * done (onRequestSent) and the answer (onHeaders / onResponseStart). A
 * watchdog armed before the attempt starts fails it when none of those comes
 * for the stall bound. Time spent reading the caller's source, while the
 * transport holds nothing of ours, is not counted. Once the answer's status
 * has come the watchdog stops: the status is the upload's result, and its
 * body is never read.
 *
 * Where no transport event arrives (a global fetch replaced by one that drops
 * the dispatcher option, or an interceptor such as MSW), the body stream's
 * pulls stand in for the transport's progress, and the stream's end for the
 * body sent. They run a chunk or two ahead of the socket.
 *
 * Browsers, Bun and Deno have no such dispatcher, and the body can't be
 * watched there without changing how the platform frames it, so the hop runs
 * there on the platform's own bounds only (README "Uploads").
 */

/** How long the PUT may go with no bytes moving before it fails: two minutes. */
export const STORAGE_STALL_TIMEOUT_MS = 2 * 60 * 1000;

/** The largest body chunk handed to the transport, so each one it takes is progress. */
export const STORAGE_CHUNK_BYTES = 64 * 1024;

/** The phases an attempt goes through, in order; a stall names the one it was in. */
export const StoragePhase = { Connecting: 0, Sending: 1, Awaiting: 2 } as const;
export type StoragePhase = (typeof StoragePhase)[keyof typeof StoragePhase];

const PHASE_NAMES = [
  "connecting to the storage service",
  "sending the file",
  "waiting for the storage service to answer",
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

  constructor(phase: StoragePhase, stalledForMs?: number) {
    const named = PHASE_NAMES[phase];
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
  /** Bytes handed to the platform and not yet reported taken by the transport. */
  private outstanding = 0;
  /** Whether a read of the caller's source is pending. */
  private reading = false;

  constructor(
    private readonly limitMs: number,
    private readonly callerSignal?: AbortSignal,
  ) {
    this.signal = this.controller.signal;
    this.deadline = Date.now() + limitMs;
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
  }

  connected(): void {
    this.enter(StoragePhase.Sending);
  }

  bodySent(bytes: number): void {
    this.transportCounts = true;
    this.outstanding = Math.max(0, this.outstanding - bytes);
    this.progress();
    // The transport has taken everything handed to it and waits on the source.
    if (this.reading && this.outstanding === 0) this.pause();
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
   * A read of the caller's source starts: paused unless the transport still
   * holds bytes of ours (undici reads a chunk or two ahead). Until the
   * request reaches the dispatcher, every read pauses.
   */
  sourceReadStarted(): void {
    this.reading = true;
    if ((!this.transportCounts && !this.dispatched) || this.outstanding === 0) this.pause();
  }

  sourceReadEnded(): void {
    this.reading = false;
    this.resume();
  }

  /** A chunk handed to the platform. */
  enqueued(bytes: number): void {
    this.outstanding += bytes;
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
    const now = Date.now();
    this.deadline = now + this.limitMs;
    if (this.pausedAt !== undefined) this.pausedAt = now;
  }

  private pause(): void {
    // Once the body is sent, nothing of the source is read: the wait is the answer's.
    if (this.pausedAt === undefined && this.phase < StoragePhase.Awaiting) this.pausedAt = Date.now();
  }

  private resume(): void {
    if (this.pausedAt === undefined) return;
    this.deadline += Date.now() - this.pausedAt;
    this.pausedAt = undefined;
    if (this.timer === undefined && !this.stopped) this.schedule(Math.max(0, this.deadline - Date.now()));
  }

  private schedule(ms: number): void {
    this.timer = setTimeout(() => this.fire(), ms);
  }

  private fire(): void {
    this.timer = undefined;
    if (this.stopped) return;
    // Paused: resume() schedules the rest.
    if (this.pausedAt !== undefined) return;
    const left = this.deadline - Date.now();
    if (left > 0) return this.schedule(left);
    // A caller's abort stays the caller's.
    if (this.callerSignal?.aborted) return;
    this.stalled = new StorageTimeoutError(this.phase, this.limitMs);
    this.stop();
    this.controller.abort(this.stalled);
  }
}

/** The part of an undici dispatcher fetch calls. */
export interface FetchDispatcher {
  dispatch(options: unknown, handler: object): boolean;
}

/**
 * The dispatcher Node's fetch would use for a request given none: undici's
 * global one, which Node installs when fetch loads (the symbol is
 * undici.globalDispatcher.1 through undici 7, Node 24, and .2 from undici 8,
 * Node 26). Undefined outside Node (a browser, Bun, Deno) or where it isn't
 * found: the hop then goes without one.
 */
export function platformDispatcher(): FetchDispatcher | undefined {
  const process = (globalThis as { process?: { versions?: Record<string, string | undefined> } }).process;
  const versions = process?.versions;
  const undici = versions?.undici;
  if (typeof undici !== "string" || versions?.bun !== undefined || "Deno" in globalThis) return undefined;
  // Node loads fetch, and installs its global dispatcher, on first access.
  void globalThis.fetch;
  const major = Number.parseInt(undici, 10);
  const key = Symbol.for(major >= 8 ? "undici.globalDispatcher.2" : "undici.globalDispatcher.1");
  const found = (globalThis as Record<symbol, unknown>)[key] as Partial<FetchDispatcher> | undefined;
  return typeof found?.dispatch === "function" ? (found as FetchDispatcher) : undefined;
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
              return (...args: unknown[]) => {
                const chunk = args[0] as { byteLength?: number; length?: number } | undefined;
                watchdog.bodySent(chunk?.byteLength ?? chunk?.length ?? 0);
                return call?.apply(target, args);
              };
            case "onRequestSent":
              return (...args: unknown[]) => (watchdog.requestSent(), call?.apply(target, args));
            case "onHeaders":
            case "onResponseStart":
              return call && ((...args: unknown[]) => {
                // onHeaders(status, ...) and onResponseStart(controller, status, ...).
                const status = key === "onHeaders" ? args[0] : args[1];
                if (typeof status === "number" && status < 200) watchdog.informational();
                else watchdog.stop();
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
      return inner.dispatch(options, watched);
    },
  };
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
      watchdog.enqueued(chunk.byteLength);
      controller.enqueue(chunk);
    },
    cancel(reason) {
      return reader?.cancel(reason);
    },
  }, { highWaterMark: 0 });
}
