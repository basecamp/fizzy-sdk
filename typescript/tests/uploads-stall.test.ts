/**
 * The storage hop's bounds (README "Uploads", storage-stall.ts): the PUT is
 * bounded wherever no bytes move, never as a whole.
 *
 * Against real servers on 127.0.0.1 through the platform fetch the SDK
 * really uses (Node's undici, its global dispatcher), with only the stall
 * bound shortened through the service's test seam.
 */
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { createServer as createNetServer, type Server as NetServer, type Socket } from "node:net";
import type { AddressInfo } from "node:net";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { subscribe, unsubscribe } from "node:diagnostics_channel";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createFizzyClient, type FizzyClientOptions } from "../src/client.js";
import { FizzyError } from "../src/errors.js";
import { UploadsService, type UploadSource } from "../src/services/uploads-extensions.js";
import { StallWatchdog, isNodeFetch, storageRoute, watchedDispatcher } from "../src/services/storage-stall.js";

const SECRET = "SECRETSIG";
const MD5_OF = async (bytes: Uint8Array) => {
  const { createHash } = await import("node:crypto");
  return createHash("md5").update(bytes).digest("base64");
};

const closers: (() => Promise<void>)[] = [];
afterEach(async () => {
  await Promise.all(closers.splice(0).map((close) => close()));
});

function track(server: Server | NetServer, sockets: Set<Socket>): void {
  server.on("connection", (socket: Socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
  });
  closers.push(() => new Promise<void>((resolve) => {
    for (const socket of sockets) socket.destroy();
    server.close(() => resolve());
  }));
}

async function listening<T extends Server | NetServer>(server: T): Promise<string> {
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return `127.0.0.1:${(server.address() as AddressInfo).port}`;
}

/** A storage service over node:http: `handle` answers each PUT, or doesn't. */
async function storage(handle: (req: IncomingMessage, res: ServerResponse, n: number) => void) {
  const seen: { headers: IncomingMessage["headers"]; bytes: number }[] = [];
  const sockets = new Set<Socket>();
  const server = createServer((req, res) => handle(req, res, seen.push({ headers: req.headers, bytes: 0 }) - 1));
  track(server, sockets);
  const host = await listening(server);
  return { url: `http://${host}/bucket/key?X-Amz-Signature=${SECRET}`, seen, connections: () => sockets.size };
}

/** A storage host on raw TCP: it accepts, and `serve` decides what it does with the socket. */
async function blackHole(serve: (socket: Socket) => void) {
  const sockets = new Set<Socket>();
  let accepted = 0;
  const server = createNetServer((socket) => {
    accepted++;
    serve(socket);
  });
  track(server, sockets);
  const host = await listening(server);
  return { url: `http://${host}/bucket/key?X-Amz-Signature=${SECRET}`, accepted: () => accepted };
}

/** The API: answers the create with a direct upload to `putUrl` for `size` bytes of `md5`. */
async function api(putUrl: () => string, size: () => number, md5: () => string) {
  const sockets = new Set<Socket>();
  const server = createServer((req, res) => {
    req.resume();
    req.on("end", () => {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        id: "blob-1",
        key: "k1",
        filename: "big.bin",
        content_type: "application/octet-stream",
        byte_size: size(),
        checksum: md5(),
        direct_upload: { url: putUrl(), headers: { "Content-Type": "application/octet-stream", "Content-MD5": md5() } },
        signed_id: "signed-123",
        attachable_sgid: "sgid-456",
      }));
    });
  });
  track(server, sockets);
  return `http://${await listening(server)}`;
}

interface Hop {
  service: (stallTimeoutMs: number, options?: Partial<FizzyClientOptions>) => UploadsService;
}

/** An uploads service on a real client whose create answers `putUrl`, with only the stall bound shortened. */
async function hop(putUrl: () => string, source: Uint8Array): Promise<Hop> {
  const md5 = await MD5_OF(source);
  const origin = await api(putUrl, () => source.byteLength, () => md5);
  return {
    service: (stallTimeoutMs, options = {}) => {
      const client = createFizzyClient({ accessToken: "test-token", baseUrl: `${origin}/999`, ...options } as FizzyClientOptions);
      return new UploadsService(client.raw, undefined, undefined, `${origin}/999`, { retryBaseDelayMs: 1, stallTimeoutMs });
    },
  };
}

const TEXT = new TextEncoder().encode("hello upload");

/** Everything a caller, a log or a hook could render of an error. */
function renderings(err: unknown): string {
  const parts: string[] = [];
  let at: unknown = err;
  for (let depth = 0; at !== undefined && at !== null && depth < 8; depth++) {
    parts.push(String(at));
    if (at instanceof Error) parts.push(at.message, at.stack ?? "");
    try { parts.push(JSON.stringify(at)); } catch { /* circular */ }
    if (at instanceof FizzyError) parts.push(at.hint ?? "");
    at = (at as { cause?: unknown }).cause;
  }
  return parts.join("\n");
}

async function caught(promise: Promise<unknown>): Promise<FizzyError> {
  const err = await promise.then(() => undefined, (e: unknown) => e);
  expect(err).toBeInstanceOf(FizzyError);
  return err as FizzyError;
}

/** A stall: the SDK's retryable network error naming the phase, never a cancellation, naming only the URL's origin. */
function expectStall(err: FizzyError, phase: string): void {
  expect(err.code).toBe("network");
  expect(err.retryable).toBe(true);
  expect(err.message).toContain(`while ${phase}`);
  expect(err.message).toMatch(/^The upload to http:\/\/127\.0\.0\.1:\d+ stalled: no bytes moved for /);
  expect(err.cause?.name).toBe("TimeoutError");
  expect(err.cause).not.toBeInstanceOf(DOMException);
  expect(renderings(err)).not.toContain(SECRET);
  expect(renderings(err)).not.toContain("AbortError");
}

const asBlob = (bytes: Uint8Array) => new Blob([bytes as Uint8Array<ArrayBuffer>]);
const asStream = (bytes: Uint8Array, chunk = 256 * 1024): UploadSource => ({
  size: bytes.byteLength,
  stream: () => {
    let at = 0;
    return new ReadableStream<Uint8Array>({
      pull(controller) {
        if (at >= bytes.byteLength) return controller.close();
        controller.enqueue(bytes.slice(at, at + chunk));
        at += chunk;
      },
    }, { highWaterMark: 0 });
  },
});

describe("the storage hop's bounds", () => {
  it("watches the attempt at Node's transport: connected, each chunk taken, the body sent", async () => {
    // The seam under every test below: the dispatcher the SDK wraps is
    // undici's global one, and its events reach the watchdog.
    const dispatcher = storageRoute(globalThis.fetch)?.dispatcher;
    expect(dispatcher, "Node's fetch has a global dispatcher to watch").toBeDefined();
    const store = await storage((req, res) => {
      req.resume();
      req.on("end", () => res.writeHead(204).end());
    });
    const watchdog = new StallWatchdog(60_000);
    const response = await fetch(store.url, {
      method: "PUT",
      body: new Uint8Array(1024),
      signal: watchdog.signal,
      dispatcher: watchedDispatcher(dispatcher!, watchdog),
    } as RequestInit);
    watchdog.stop();
    expect(response.status).toBe(204);
    expect(watchdog.measuredAtTransport).toBe(true);
    expect(watchdog.current()).toBe(2);
  });

  it("watches through a dispatcher only where the global fetch is Node's own", () => {
    // Node's fetch takes the dispatcher the SDK wraps; any other fetch is
    // the app's, and is called with no dispatcher of the SDK's choosing.
    expect(isNodeFetch(globalThis.fetch)).toBe(true);
    const route = storageRoute(globalThis.fetch);
    expect(typeof route?.dispatcher?.dispatch).toBe("function");
    const replaced = ((input: RequestInfo | URL, init?: RequestInit) => fetch(input, init)) as typeof fetch;
    expect(isNodeFetch(replaced)).toBe(false);
    expect(storageRoute(replaced)).toEqual({});
    // Node 20.0 to 20.11's fetch, which names its loader rather than the module.
    const node20 = new Function("lazyUndici", "return async function fetch(input, init = undefined) {\n    return lazyUndici().fetch(input, init);\n  }")(() => ({ fetch }));
    expect(isNodeFetch(node20)).toBe(true);
  });

  it("fails a PUT the storage service takes and never answers, as a retryable network error naming the wait", async () => {
    const store = await storage((req) => req.resume());
    const { service } = await hop(() => store.url, TEXT);
    const started = Date.now();
    const err = await caught(service(300, { enableRetry: false }).upload(TEXT, { filename: "big.bin" }));
    expectStall(err, "waiting for the storage service to answer");
    expect(Date.now() - started).toBeLessThan(5_000);
    expect(store.seen).toHaveLength(1);
  });

  it("resends a PUT the storage service never answered, from the first byte with the same headers", async () => {
    const bodies: Buffer[] = [];
    const store = await storage((req, res, n) => {
      const chunks: Buffer[] = [];
      req.on("data", (c: Buffer) => chunks.push(c));
      req.on("end", () => {
        bodies.push(Buffer.concat(chunks));
        if (n > 0) res.writeHead(204).end();
      });
    });
    const { service } = await hop(() => store.url, TEXT);
    const file = await service(300).upload(TEXT, { filename: "big.bin" });
    expect(file.signedId).toBe("signed-123");
    expect(store.seen).toHaveLength(2);
    expect(bodies.map((b) => b.toString())).toEqual(["hello upload", "hello upload"]);
    const [first, second] = store.seen.map((s) => s.headers);
    for (const name of ["content-md5", "content-type", "content-length", "user-agent"]) {
      expect(second![name], name).toBe(first![name]);
    }
  });

  it.each<[string, (bytes: Uint8Array) => UploadSource]>([
    ["bytes", (bytes) => bytes],
    ["a Blob", asBlob],
    ["a stream", (bytes) => asStream(bytes)],
  ])("fails a PUT of %s whose body the storage service stops taking, naming the send", async (_, source) => {
    // Far more than the loopback's socket buffers hold, so the transport
    // blocks with most of the file unsent.
    const big = new Uint8Array(64 * 1024 * 1024);
    const hole = await blackHole((socket) => socket.pause());
    const { service } = await hop(() => hole.url, big);
    const started = Date.now();
    const err = await caught(service(400, { enableRetry: false }).upload(source(big), { filename: "big.bin" }));
    expectStall(err, "sending the file");
    expect(Date.now() - started).toBeLessThan(8_000);
    expect(hole.accepted()).toBe(1);
  }, 20_000);

  it.each<[string, (bytes: Uint8Array) => UploadSource]>([
    ["bytes", (bytes) => bytes],
    ["a Blob", asBlob],
    ["a stream", (bytes) => asStream(bytes)],
  ])("lets a slow but progressing PUT of %s run past the bound", async (_, source) => {
    // Storage reads a burst, then rests for 200 ms, under the bound, again and
    // again, for several bounds in all: a whole-transfer cap of the bound
    // would fail it, and so would a body handed to the transport whole,
    // which reports nothing until the socket has drained it. It reads the
    // last half without resting, more than the socket buffers in between
    // can hold (Linux autotunes a receive buffer up to tcp_rmem's max), so
    // what is still in flight once the body is sent drains well inside the
    // bound and the wait for the answer stays under it.
    const stall = 500;
    const burst = 4 * 1024 * 1024;
    const rests = 9;
    const big = new Uint8Array(2 * rests * burst);
    let reading = 0;
    const store = await storage((req, res) => {
      const started = Date.now();
      let got = 0;
      let sinceRest = 0;
      req.on("data", (c: Buffer) => {
        got += c.length;
        sinceRest += c.length;
        if (sinceRest >= burst && got <= rests * burst) {
          sinceRest = 0;
          req.pause();
          setTimeout(() => req.resume(), 200);
        }
      });
      req.on("end", () => {
        reading = Date.now() - started;
        res.writeHead(got === big.byteLength ? 204 : 400).end();
      });
    });
    const { service } = await hop(() => store.url, big);
    const started = Date.now();
    const file = await service(stall, { enableRetry: false }).upload(source(big), { filename: "big.bin" });
    expect(file.signedId).toBe("signed-123");
    expect(Date.now() - started, "the test must outlast the bound to tell it from a cap").toBeGreaterThan(3 * stall);
    expect(reading).toBeGreaterThan(3 * stall);
    expect(store.seen).toHaveLength(1);
  }, 30_000);

  it("lets a steady PUT of a stream yielding one huge chunk run past the bound", async () => {
    // The caller's stream yields the whole file as one chunk. Handed to the
    // transport whole, undici writes it in one go and reports nothing until
    // the socket has drained all of it, far longer than the bound at the
    // rate storage reads. Storage reads steadily, resting a few ms at a time,
    // well under the bound, at a rate that takes several bounds over the
    // first three quarters; the rest it reads without resting, so what is in
    // flight once the body is sent drains well inside the bound.
    const stall = 500;
    const rate = 8 * 1024; // bytes per ms
    const big = new Uint8Array(32 * 1024 * 1024);
    const throttled = (big.byteLength * 3) / 4;
    let reading = 0;
    const store = await storage((req, res) => {
      const started = Date.now();
      let got = 0;
      req.on("data", (c: Buffer) => {
        got += c.length;
        const ahead = got / rate - (Date.now() - started);
        if (got < throttled && ahead > 5) {
          req.pause();
          setTimeout(() => req.resume(), ahead);
        }
      });
      req.on("end", () => {
        reading = Date.now() - started;
        res.writeHead(got === big.byteLength ? 204 : 400).end();
      });
    });
    const { service } = await hop(() => store.url, big);
    const started = Date.now();
    const file = await service(stall, { enableRetry: false }).upload(asStream(big, big.byteLength), { filename: "big.bin" });
    expect(file.signedId).toBe("signed-123");
    expect(Date.now() - started, "the test must outlast the bound to tell it from a cap").toBeGreaterThan(3 * stall);
    expect(reading).toBeGreaterThan(3 * stall);
    expect(store.seen).toHaveLength(1);
  }, 30_000);

  it("doesn't count time spent reading the caller's source", async () => {
    const stall = 300;
    const store = await storage((req, res) => {
      req.resume();
      req.on("end", () => res.writeHead(204).end());
    });
    const { service } = await hop(() => store.url, TEXT);
    // Each read of the source takes twice the bound: a slow pipe or network
    // file system is not the storage service stalling.
    const slow: UploadSource = {
      size: TEXT.byteLength,
      stream: () => {
        let at = 0;
        return new ReadableStream<Uint8Array>({
          async pull(controller) {
            await new Promise((r) => setTimeout(r, 2 * stall));
            if (at >= TEXT.byteLength) return controller.close();
            controller.enqueue(TEXT.slice(at, at + 4));
            at += 4;
          },
        }, { highWaterMark: 0 });
      },
    };
    const file = await service(stall, { enableRetry: false }).upload(slow, { filename: "big.bin" });
    expect(file.signedId).toBe("signed-123");
    expect(store.seen).toHaveLength(1);
  });

  it("doesn't count time spent opening the caller's source again for a resend", async () => {
    const stall = 300;
    let puts = 0;
    const store = await storage((req, res) => {
      req.resume();
      req.on("end", () => res.writeHead(puts++ === 0 ? 503 : 204).end());
    });
    const { service } = await hop(() => store.url, TEXT);
    // The first PUT sends the stream opened before the create; the resend
    // opens the source again, which blocks for twice the bound, as a factory
    // opening a file on a slow network mount can.
    let opened = 0;
    const slowReopen: UploadSource = {
      size: TEXT.byteLength,
      stream: () => {
        // The first two opens are the hash and the first PUT's.
        if (opened++ >= 2) {
          const until = performance.now() + 2 * stall;
          while (performance.now() < until) { /* blocked opening */ }
        }
        return new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(TEXT);
            controller.close();
          },
        });
      },
    };
    // A fetch that drops the dispatcher, as an interceptor can, after a
    // moment: the hop is then timed by the body's pulls alone, from the
    // attempt's start, with no transport event to re-arm it first.
    const platform = globalThis.fetch;
    globalThis.fetch = (async (input: RequestInfo | URL) => {
      await new Promise((r) => setTimeout(r, 20));
      return platform(input);
    }) as typeof fetch;
    try {
      const file = await service(stall).upload(slowReopen, { filename: "big.bin" });
      expect(file.signedId).toBe("signed-123");
    } finally {
      globalThis.fetch = platform;
    }
    expect(opened).toBe(3);
    expect(puts).toBe(2);
  });

  it("fails a PUT whose storage service stops reading while the next read of the source is pending, naming the send", async () => {
    // undici reports a chunk taken (onBodySent) as soon as it is written to
    // the socket, before it waits for the socket to drain, and the platform
    // reads the source a chunk ahead of the transport. The source here
    // answers at once while the socket has room, and once the storage
    // service has stopped reading (the socket still needs draining a few ms
    // after the write) never answers: the transport holds the file's bytes
    // while that read is pending, and the wait is the storage service's.
    const stall = 400;
    const big = new Uint8Array(64 * 1024 * 1024);
    const hole = await blackHole((socket) => socket.pause());
    const port = Number(new URL(hole.url).port);
    let client: Socket | undefined;
    const sent = (message: unknown) => {
      const socket = (message as { socket?: Socket }).socket;
      if (socket?.remotePort === port) client = socket;
    };
    subscribe("undici:client:sendHeaders", sent);
    let opened = 0;
    let hung = false;
    let hanging!: () => void;
    const hangs = new Promise<void>((r) => (hanging = r));
    const source: UploadSource = {
      size: big.byteLength,
      stream: () => {
        const putting = opened++ > 0;
        let at = 0;
        let release: (() => void) | undefined;
        return new ReadableStream<Uint8Array>({
          async pull(controller) {
            if (putting) {
              await new Promise((r) => setTimeout(r, 5));
              if (client?.writableNeedDrain) {
                hung = true;
                hanging();
                await new Promise<void>((r) => (release = r));
              }
            }
            if (at >= big.byteLength) return controller.close();
            controller.enqueue(big.subarray(at, at + 64 * 1024));
            at += 64 * 1024;
          },
          cancel() {
            release?.();
          },
        }, { highWaterMark: 0 });
      },
    };
    const { service } = await hop(() => hole.url, big);
    const caller = new AbortController();
    try {
      const upload = service(stall, { enableRetry: false }).upload(source, { filename: "big.bin" }, { signal: caller.signal });
      const outcome = await Promise.race([
        upload.then(() => "uploaded", (e: unknown) => e),
        // Counted from the source's hang, so neither hashing nor filling the socket buffers eats into it.
        hangs.then(() => new Promise((r) => setTimeout(() => r("still live four bounds after the hang"), 4 * stall))),
      ]);
      expect(hung, "the source's read was pending while the socket needed draining").toBe(true);
      expect(outcome).toBeInstanceOf(FizzyError);
      expectStall(outcome as FizzyError, "sending the file");
    } finally {
      caller.abort(new Error("test over"));
      unsubscribe("undici:client:sendHeaders", sent);
    }
  }, 30_000);

  it("times the bound on the monotonic clock: a wall clock stepped forward fails nothing", async () => {
    const watchdog = new StallWatchdog(1_000);
    watchdog.dispatch();
    watchdog.connected();
    try {
      await new Promise((r) => setTimeout(r, 500));
      watchdog.bodySent();
      const wall = Date.now();
      vi.spyOn(Date, "now").mockImplementation(() => wall + 3_600_000);
      // Past the first timer (1 s), well inside the bound re-armed at 500 ms.
      await new Promise((r) => setTimeout(r, 700));
      expect(watchdog.stalled).toBeUndefined();
      expect(watchdog.signal.aborted).toBe(false);
    } finally {
      vi.restoreAllMocks();
      watchdog.stop();
    }
  });

  it("times the bound on the monotonic clock: a wall clock stepped back still stalls", async () => {
    const watchdog = new StallWatchdog(300);
    watchdog.dispatch();
    watchdog.connected();
    try {
      const wall = Date.now();
      vi.spyOn(Date, "now").mockImplementation(() => wall - 3_600_000);
      await new Promise((r) => setTimeout(r, 900));
      expect(watchdog.stalled?.message).toBe("stalled: no bytes moved for 0.3 s while sending the file");
      expect(watchdog.signal.aborted).toBe(true);
    } finally {
      vi.restoreAllMocks();
      watchdog.stop();
    }
  });

  it("leaves the caller's abort the caller's, not a stall", async () => {
    const store = await storage((req) => req.resume());
    const { service } = await hop(() => store.url, TEXT);
    const controller = new AbortController();
    const reason = new Error("caller stopped");
    setTimeout(() => controller.abort(reason), 100);
    const err = await service(1_000).upload(TEXT, { filename: "big.bin" }, { signal: controller.signal }).catch((e: unknown) => e);
    expect(err).toBe(reason);
    expect(store.seen).toHaveLength(1);
  });

  it("leaves the caller's abort the caller's when it lands after a stall, before the fetch fails", async () => {
    const { service } = await hop(() => "http://127.0.0.1:9/bucket/key", TEXT);
    const controller = new AbortController();
    const reason = new Error("caller stopped");
    const platform = globalThis.fetch;
    // A PUT that never answers: the watchdog fires, and the caller cancels
    // in the moment before the fetch's rejection reaches the SDK.
    globalThis.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
      if (input instanceof Request && input.method === "PUT") {
        return new Promise((_, reject) => {
          input.signal.addEventListener("abort", () => {
            controller.abort(reason);
            reject(input.signal.reason);
          }, { once: true });
        });
      }
      return platform(input, init);
    }) as typeof fetch;
    try {
      const err = await service(200, { enableRetry: false })
        .upload(TEXT, { filename: "big.bin" }, { signal: controller.signal })
        .catch((e: unknown) => e);
      expect(err).toBe(reason);
    } finally {
      globalThis.fetch = platform;
    }
  });

  it("hands an app's own global fetch no dispatcher, and still bounds the PUT by the body's pulls", async () => {
    const store = await storage((req) => req.resume());
    const { service } = await hop(() => store.url, TEXT);
    const platform = globalThis.fetch;
    const given: unknown[] = [];
    globalThis.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
      if (input instanceof Request && input.method === "PUT") given.push(init);
      return platform(input, init);
    }) as typeof fetch;
    try {
      const err = await caught(service(300, { enableRetry: false }).upload(TEXT, { filename: "big.bin" }));
      expectStall(err, "waiting for the storage service to answer");
    } finally {
      globalThis.fetch = platform;
    }
    expect(given).toEqual([undefined]);
  });

  it("names undici's own connect bound as the same timeout", async () => {
    const platform = globalThis.fetch;
    let puts = 0;
    globalThis.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
      if (input instanceof Request && input.method === "PUT") {
        puts++;
        const cause = Object.assign(new Error("Connect Timeout Error"), { code: "UND_ERR_CONNECT_TIMEOUT" });
        return Promise.reject(new TypeError("fetch failed", { cause }));
      }
      return platform(input, init);
    }) as typeof fetch;
    try {
      const { service } = await hop(() => `https://storage.example.test/bucket/key?X-Amz-Signature=${SECRET}`, TEXT);
      const err = await caught(service(60_000).upload(TEXT, { filename: "big.bin" }));
      expect(err.code).toBe("network");
      expect(err.retryable).toBe(true);
      expect(err.message).toBe("The upload to https://storage.example.test timed out while connecting to the storage service");
      expect(err.cause?.name).toBe("TimeoutError");
      expect(puts).toBe(3);
    } finally {
      globalThis.fetch = platform;
    }
  });

  it("leaves an undici MockAgent that Node's fetch uses unwrapped", async () => {
    // Node's fetch hands a MockAgent the request's bytes only when the
    // dispatcher it is given says isMockActive: wrapped, an app's body
    // matcher would see a stream rather than the bytes the app gave.
    const real = storageRoute(globalThis.fetch)?.dispatcher;
    expect(real).toBeDefined();
    const major = Number.parseInt(process.versions.undici!, 10);
    const key = Symbol.for(major >= 8 ? "undici.globalDispatcher.2" : "undici.globalDispatcher.1");
    const descriptor = Object.getOwnPropertyDescriptor(globalThis, key)!;
    const mock = { isMockActive: true, dispatch: (options: unknown, handler: object) => real!.dispatch(options, handler) };
    Object.defineProperty(globalThis, key, { ...descriptor, value: mock });
    try {
      expect(storageRoute(globalThis.fetch)).toBeUndefined();
      // An app's wrapper of Node's fetch reaches the same mock.
      expect(storageRoute((input: RequestInfo | URL, init?: RequestInit) => fetch(input, init))).toBeUndefined();
      const store = await storage((req, res) => {
        req.resume();
        req.on("end", () => res.writeHead(204).end());
      });
      const { service } = await hop(() => store.url, TEXT);
      const file = await service(300, { enableRetry: false }).upload(TEXT, { filename: "big.bin" });
      expect(file.signedId).toBe("signed-123");
    } finally {
      Object.defineProperty(globalThis, key, descriptor);
    }
    expect(storageRoute(globalThis.fetch)?.dispatcher).toBe(real);

    // A MockAgent in the slot Node's fetch doesn't read (an npm undici of
    // another major, which leaves Node's slot a wrapper hiding the flag) is
    // not the one fetch asks: the PUT is still watched through Node's slot.
    const other = Symbol.for(major >= 8 ? "undici.globalDispatcher.1" : "undici.globalDispatcher.2");
    const otherDescriptor = Object.getOwnPropertyDescriptor(globalThis, other);
    Object.defineProperty(globalThis, other, otherDescriptor ? { ...otherDescriptor, value: mock } : { value: mock, configurable: true, writable: true });
    try {
      expect(storageRoute(globalThis.fetch)?.dispatcher).toBe(real);
    } finally {
      if (otherDescriptor) Object.defineProperty(globalThis, other, otherDescriptor);
      else delete (globalThis as Record<symbol, unknown>)[other];
    }
  });

  it("finds the dispatcher in a fresh process that has not used fetch yet", async () => {
    // Node's fetch global is a stub that loads undici only when called; an
    // app whose API calls go through its own transport reaches the first
    // storage PUT with undici unloaded, and the hop must still be watched.
    const child = fileURLToPath(new URL("./fixtures/platform-dispatcher-child.ts", import.meta.url));
    const result = await new Promise<{ code: number | null; out: string }>((resolve) => {
      const proc = spawn(process.execPath, ["--import", "tsx", child], {
        cwd: fileURLToPath(new URL("..", import.meta.url)),
      });
      let out = "";
      proc.stdout.on("data", (d: Buffer) => (out += d.toString()));
      proc.stderr.on("data", (d: Buffer) => (out += d.toString()));
      const kill = setTimeout(() => proc.kill(), 20_000);
      proc.on("close", (code) => {
        clearTimeout(kill);
        resolve({ code, out });
      });
    });
    expect(result.code, result.out).toBe(0);
    expect(JSON.parse(result.out.trim().split("\n").pop()!)).toEqual({ found: true });
  }, 30_000);

  // Node 24 and later honour HTTPS_PROXY in fetch under NODE_USE_ENV_PROXY,
  // read once per process: so in a child.
  const nodeMajor = Number(process.versions.node.split(".")[0]);
  it.skipIf(nodeMajor < 24)("bounds a PUT through a proxy that takes the CONNECT and never answers", async () => {
    const connects: string[] = [];
    const proxy = await blackHole((socket) => {
      socket.once("data", (data: Buffer) => connects.push(data.toString("latin1").split("\r\n")[0]!));
    });
    const origin = await api(() => `https://storage.example.test/bucket/key?X-Amz-Signature=${SECRET}`, () => TEXT.byteLength, () => "u5DT3gEmPtJ7lZyy7/An+Q==");
    const child = fileURLToPath(new URL("./fixtures/storage-proxy-child.ts", import.meta.url));
    const result = await new Promise<{ code: number | null; out: string }>((resolve) => {
      const proc = spawn(process.execPath, ["--import", "tsx", child, `${origin}/999`], {
        env: { ...process.env, NODE_USE_ENV_PROXY: "1", HTTPS_PROXY: `http://${new URL(proxy.url).host}`, HTTP_PROXY: "", NO_PROXY: "127.0.0.1" },
        cwd: fileURLToPath(new URL("..", import.meta.url)),
      });
      let out = "";
      proc.stdout.on("data", (d: Buffer) => (out += d.toString()));
      proc.stderr.on("data", (d: Buffer) => (out += d.toString()));
      const kill = setTimeout(() => proc.kill(), 20_000);
      proc.on("close", (code) => {
        clearTimeout(kill);
        resolve({ code, out });
      });
    });
    expect(result.code, result.out).toBe(0);
    const reported = JSON.parse(result.out.trim().split("\n").pop()!) as { code: string; retryable: boolean; message: string; elapsed: number };
    expect(reported.code).toBe("network");
    expect(reported.retryable).toBe(true);
    expect(reported.message).toBe("The upload to https://storage.example.test stalled: no bytes moved for 0.5 s while connecting to the storage service");
    expect(reported.elapsed).toBeLessThan(5_000);
    expect(connects).toEqual(["CONNECT storage.example.test:443 HTTP/1.1"]);
  }, 30_000);
});
