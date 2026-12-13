/**
 * uploads.download (README "Downloads", services/download.ts): the two-hop
 * download, against real servers on 127.0.0.1 through the platform fetch the
 * SDK really uses (Node's undici). Mirrors Go's download_test.go.
 */
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import type { AddressInfo, Socket } from "node:net";
import { gzipSync } from "node:zlib";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createFizzyClient, type FizzyClientOptions } from "../src/client.js";
import { CookieAuth } from "../src/auth/cookie-auth.js";
import { FizzyError } from "../src/errors.js";
import { defaultExecutor, type ExecutorRequest, type RequestExecutor } from "../src/executor.js";
import type { FizzyHooks, RequestInfo } from "../src/hooks.js";
import { UploadsService, type StorageHopSettings } from "../src/services/uploads-extensions.js";
import { downloadURL, filenameFromURL, type DownloadResult } from "../src/services/download.js";

const SECRET = "SIGNEDSECRET";
const BLOB_PATH = "/999/rails/active_storage/blobs/redirect/eyJfcmFpbHMi--abc/q3%20report.pdf";

type Answer = (req: IncomingMessage, res: ServerResponse) => void;
interface Seen {
  method: string;
  url: string;
  headers: IncomingMessage["headers"];
}

const closers: (() => Promise<void>)[] = [];
afterEach(async () => {
  await Promise.all(closers.splice(0).map((close) => close()));
});

/** A server answering each request with the next of `answers` (500 past them), recording it. */
async function serve(...answers: Answer[]) {
  const seen: Seen[] = [];
  const sockets = new Set<Socket>();
  const server: Server = createServer((req, res) => {
    const i = seen.push({ method: req.method ?? "", url: req.url ?? "", headers: req.headers }) - 1;
    const answer = answers[i];
    if (answer) answer(req, res);
    else res.writeHead(500).end();
  });
  server.on("connection", (socket: Socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
  });
  closers.push(() => new Promise<void>((resolve) => {
    for (const socket of sockets) socket.destroy();
    server.close(() => resolve());
  }));
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  return { origin, seen };
}

const redirectTo = (location: string): Answer => (_req, res) => {
  res.writeHead(302, { Location: location }).end();
};
const file200 = (body: string, contentType: string): Answer => (_req, res) => {
  res.writeHead(200, { "Content-Type": contentType, "Content-Length": String(Buffer.byteLength(body)) }).end(body);
};
const status = (code: number, headers: Record<string, string> = {}): Answer => (_req, res) => {
  res.writeHead(code, headers).end();
};
/** Holds the request until the client hangs up (or the test's servers close). */
const never: Answer = () => {};

/** Every rendering of an error: its message, hint, stack and JSON, down its cause chain. */
function rendered(error: unknown): string {
  const parts: string[] = [];
  let at: unknown = error;
  for (let depth = 0; at !== undefined && at !== null && depth < 8; depth++) {
    parts.push(String(at));
    if (at instanceof Error) parts.push(at.message, at.stack ?? "");
    if (at instanceof FizzyError) parts.push(at.hint ?? "");
    try {
      parts.push(JSON.stringify(at));
    } catch {
      // circular
    }
    at = (at as { cause?: unknown }).cause;
  }
  return parts.join("\n");
}

async function failure(promise: Promise<unknown>): Promise<FizzyError> {
  const error = await promise.then(
    () => expect.unreachable("expected the download to fail"),
    (e: unknown) => e,
  );
  expect(error).toBeInstanceOf(FizzyError);
  return error as FizzyError;
}

async function text(result: DownloadResult): Promise<string> {
  return new Response(result.body).text();
}

/** A client on `api`, and its uploads service with backoff shortened through the storage-hop seam. */
function uploads(api: { origin: string }, options: Partial<FizzyClientOptions> = {}, hop: Partial<StorageHopSettings> = {}) {
  const client = createFizzyClient({
    ...(options.auth || options.executor ? {} : { accessToken: "test-token" }),
    baseUrl: `${api.origin}/999`,
    ...options,
  });
  return new UploadsService(client.raw, undefined, undefined, undefined, { retryBaseDelayMs: 1, ...hop });
}

/** Hooks that record what they saw. */
function recordingHooks() {
  const urls: string[] = [];
  const errors: string[] = [];
  let retries = 0;
  const hooks: FizzyHooks = {
    onRequestStart: (info: RequestInfo) => urls.push(`${info.method} ${info.url}`),
    onRequestEnd: (info, result) => {
      urls.push(`${info.method} ${info.url}`);
      if (result.error) errors.push(rendered(result.error));
    },
    onRetry: (info, _attempt, error) => {
      retries++;
      urls.push(`${info.method} ${info.url}`);
      errors.push(rendered(error));
    },
  };
  return { hooks, urls, errors, retries: () => retries };
}

describe("uploads.download", () => {
  it("follows the redirect without credentials, and the hooks see hop 1 at its origin alone", async () => {
    const storage = await serve(file200("FILEBYTES", "application/pdf"));
    const api = await serve(redirectTo(`${storage.origin}/bucket/key?X-Amz-Signature=${SECRET}`));
    const recorded = recordingHooks();
    const result = await uploads(api, { hooks: recorded.hooks }).download(`${BLOB_PATH}?disposition=attachment`);
    expect(await text(result)).toBe("FILEBYTES");
    expect(result).toMatchObject({ contentType: "application/pdf", contentLength: 9, filename: "q3 report.pdf" });

    expect(api.seen).toHaveLength(1);
    const hop1 = api.seen[0]!;
    expect(hop1.method).toBe("GET");
    expect(hop1.url).toBe(`${BLOB_PATH}?disposition=attachment`);
    expect(hop1.headers.authorization).toBe("Bearer test-token");
    expect(hop1.headers["user-agent"]).toMatch(/^fizzy-sdk-ts\//);
    // Node's fetch adds its own "accept: */*"; the SDK's JSON headers are absent.
    expect(hop1.headers.accept).not.toBe("application/json");
    expect(hop1.headers["content-type"]).toBeUndefined();
    expect(hop1.headers["cache-control"]).toBeUndefined();

    expect(storage.seen).toHaveLength(1);
    const hop2 = storage.seen[0]!;
    expect(hop2.url).toBe(`/bucket/key?X-Amz-Signature=${SECRET}`);
    expect(hop2.headers.authorization).toBeUndefined();
    expect(hop2.headers.cookie).toBeUndefined();
    expect(hop2.headers["content-type"]).toBeUndefined();
    expect(hop2.headers["user-agent"]).toMatch(/^fizzy-sdk-ts\//);

    // One start and one end, both at the API's origin; hop 2 never.
    expect(recorded.urls).toEqual([`GET ${api.origin}`, `GET ${api.origin}`]);
  });

  it("hands the client's transport hop 1 with the User-Agent and credentials alone", async () => {
    const storage = await serve(file200("x", "text/plain"));
    const api = await serve(redirectTo(`${storage.origin}/k`));
    const sent: Request[] = [];
    const result = await uploads(api, {
      fetch: (request) => {
        sent.push(request.clone());
        return globalThis.fetch(request);
      },
    }).download(BLOB_PATH);
    await text(result);
    expect(sent).toHaveLength(1);
    expect([...sent[0]!.headers.keys()].sort()).toEqual(["authorization", "user-agent"]);
    expect(sent[0]!.redirect).toBe("manual");
    // The client's transport never sees hop 2.
    expect(storage.seen).toHaveLength(1);
  });

  it("moves an absolute URL to the API's origin, keeping its path and query", async () => {
    const storage = await serve(file200("x", "text/plain"));
    const api = await serve(redirectTo(`${storage.origin}/k`));
    const result = await uploads(api).download(`https://elsewhere.example${BLOB_PATH}?disposition=attachment#frag`);
    await text(result);
    expect(api.seen.map((s) => s.url)).toEqual([`${BLOB_PATH}?disposition=attachment`]);
  });

  it("refuses a URL that is neither a path nor an absolute http(s) URL before any request", async () => {
    const api = await serve();
    const service = uploads(api);
    for (const raw of ["", "//evil.example/x", "relative/path", "ftp://host/x", "mailto:a@b", "https:///nohost", "https:/host/x", "/\\evil.example/x", "/\t/evil.example/x", "javascript:alert(1)"]) {
      const error = await failure(service.download(raw));
      expect(error.code, JSON.stringify(raw)).toBe("usage");
    }
    expect(api.seen).toHaveLength(0);
  });

  it("returns hop 1's own 2xx as the file", async () => {
    const api = await serve(file200("<svg/>", "image/svg+xml"));
    const result = await uploads(api).download("/999/files/notes");
    expect(await text(result)).toBe("<svg/>");
    expect(result).toMatchObject({ contentType: "image/svg+xml", filename: "notes", contentLength: 6 });
  });

  it("treats a redirect to sign in as an auth error, without a second hop", async () => {
    for (const location of ["/session/new", "/session/menu", "/session"]) {
      const api = await serve(redirectTo(location));
      const error = await failure(uploads(api).download(BLOB_PATH));
      expect(error.code, location).toBe("auth_required");
      expect(error.httpStatus).toBe(302);
      expect(api.seen).toHaveLength(1);
    }
  });

  it("follows a same-origin Disk redirect without the session cookie", async () => {
    const api = await serve(redirectTo(`/999/rails/active_storage/disk/${SECRET}/q3.pdf`), file200("DISK", "application/octet-stream"));
    const result = await uploads(api, { auth: new CookieAuth("session_token=test-token") }).download(BLOB_PATH);
    expect(await text(result)).toBe("DISK");
    expect(api.seen).toHaveLength(2);
    expect(api.seen[0]!.headers.cookie).toBe("session_token=test-token");
    expect(api.seen[1]!.url).toBe(`/999/rails/active_storage/disk/${SECRET}/q3.pdf`);
    expect(api.seen[1]!.headers.cookie).toBeUndefined();
    expect(api.seen[1]!.headers.authorization).toBeUndefined();
  });

  it("refuses an unsafe Location as an API error on the 3xx, rendering none of it", async () => {
    for (const location of ["", "http://storage.example/k", "https://user:pw@storage.example/k", "ftp://storage.example/k", "https://%zz"]) {
      const api = await serve((_req, res) => {
        res.writeHead(302, location === "" ? {} : { Location: location }).end();
      });
      const error = await failure(uploads(api).download(BLOB_PATH));
      expect(error.code, location).toBe("api_error");
      expect(error.httpStatus, location).toBe(302);
      expect(error.retryable, location).toBe(false);
      expect(api.seen, location).toHaveLength(1);
      expect(rendered(error), location).not.toContain("storage.example");
      expect(rendered(error), location).not.toContain("%zz");
    }
  });

  it("holds a typed error the client's fetch throws on hop 1 to the status rule a returned answer follows", async () => {
    const api = await serve();
    for (const [httpStatus, calls, retryable] of [
      [500, 1, false],
      [501, 1, true],
    ] as const) {
      let sent = 0;
      const throwing: typeof fetch = async () => {
        sent++;
        throw new FizzyError("api_error", "boom", { httpStatus, retryable: true });
      };
      const error = await failure(uploads(api, { fetch: throwing }).download(BLOB_PATH));
      expect(error).toMatchObject({ code: "api_error", httpStatus, retryable });
      expect(sent, String(httpStatus)).toBe(calls);
    }
    // A status the policy names is still resent.
    let sent = 0;
    const busy: typeof fetch = async () => {
      sent++;
      throw new FizzyError("api_error", "busy", { httpStatus: 503, retryable: true });
    };
    expect(await failure(uploads(api, { fetch: busy }).download(BLOB_PATH))).toMatchObject({ httpStatus: 503 });
    expect(sent).toBeGreaterThan(1);
  });

  it("resends hop 1 on 429, 502, 503 and 504 under the client's retry settings, never on 500", async () => {
    const storage = await serve(file200("ok", "text/plain"), file200("ok", "text/plain"));
    let api = await serve(status(503, { "Retry-After": "0" }), status(429), redirectTo(`${storage.origin}/k`));
    const recorded = recordingHooks();
    await text(await uploads(api, { hooks: recorded.hooks }).download(BLOB_PATH));
    expect(api.seen).toHaveLength(3);
    expect(recorded.retries()).toBe(2);
    expect(recorded.urls.every((u) => u === `GET ${api.origin}`)).toBe(true);

    api = await serve(status(502), status(504), redirectTo(`${storage.origin}/k`));
    await text(await uploads(api).download(BLOB_PATH));
    expect(api.seen).toHaveLength(3);

    api = await serve(status(500), redirectTo(`${storage.origin}/k`));
    let error = await failure(uploads(api).download(BLOB_PATH));
    expect(error).toMatchObject({ code: "api_error", httpStatus: 500, retryable: false });
    expect(api.seen).toHaveLength(1);

    // Retries off: one attempt.
    api = await serve(status(503), redirectTo(`${storage.origin}/k`));
    error = await failure(uploads(api, { enableRetry: false }).download(BLOB_PATH));
    expect(error.httpStatus).toBe(503);
    expect(api.seen).toHaveLength(1);

    // Any other status is mapped as for any request, rendering no path.
    api = await serve(status(404));
    error = await failure(uploads(api).download(`${BLOB_PATH}?disposition=attachment`));
    expect(error.code).toBe("not_found");
    expect(rendered(error)).not.toContain("eyJfcmFpbHMi");
  });

  it("never resends hop 2, never follows its redirect, and never renders the signed URL", async () => {
    const foreign = await serve(file200("WRONG", "text/plain"));
    const cases: [Answer, string][] = [
      [status(503), "download failed with status 503"],
      [status(403), "download failed with status 403"],
      [redirectTo(`${foreign.origin}/elsewhere`), "redirect 302 on the signed download hop is not followed"],
    ];
    for (const [answer, message] of cases) {
      const storage = await serve(answer, file200("late", "text/plain"));
      const api = await serve(redirectTo(`${storage.origin}/k?X-Amz-Signature=${SECRET}`));
      const error = await failure(uploads(api).download(BLOB_PATH));
      expect(error.code).toBe("api_error");
      expect(error.message).toBe(message);
      expect(rendered(error)).not.toContain(SECRET);
      expect(rendered(error)).not.toContain("/k");
      expect(storage.seen).toHaveLength(1);
    }
    expect(foreign.seen).toHaveLength(0);
  });

  it("hands hop 1 to an app executor exactly once, and fetches hop 2 itself", async () => {
    const storage = await serve(file200("FILE", "text/plain"), file200("FILE", "text/plain"));
    let api = await serve(redirectTo(`${storage.origin}/k`));
    const seen: ExecutorRequest[] = [];
    const manual: RequestExecutor = async (request) => {
      seen.push(request);
      const headers = new Headers(request.headers);
      headers.set("Authorization", "Bearer app-token");
      return fetch(request.url, { method: request.method, headers, redirect: "manual", signal: request.signal });
    };
    let result = await uploads(api, { executor: manual }).download(BLOB_PATH);
    expect(await text(result)).toBe("FILE");
    expect(seen).toHaveLength(1);
    expect(seen[0]!.method).toBe("GET");
    expect([...seen[0]!.headers.keys()]).toEqual(["user-agent"]);
    expect(seen[0]!.retryPolicy.retryOn).not.toContain(500);
    expect(seen[0]!.operation.operation).toBe("UploadsDownload");
    expect(api.seen[0]!.headers.authorization).toBe("Bearer app-token");
    expect(storage.seen).toHaveLength(1);
    expect(storage.seen[0]!.headers.authorization).toBeUndefined();

    // An executor that followed the redirect has fetched the file.
    api = await serve(redirectTo(`${storage.origin}/k`));
    const following: RequestExecutor = (request) => fetch(request.url, { headers: request.headers, signal: request.signal });
    result = await uploads(api, { executor: following }).download(BLOB_PATH);
    expect(await text(result)).toBe("FILE");
    expect(storage.seen).toHaveLength(2);
  });

  it("is refused by the default executor before any request, and through a wrapper around it", async () => {
    const api = await serve(file200("WRONG", "text/plain"));
    const sdk = defaultExecutor({ accessToken: "test-token", baseUrl: api.origin });
    const rebuilding: RequestExecutor = ({ operation, method, url, headers, body, idempotent, skipAuth, retryPolicy, requestOptions }) =>
      sdk({ operation, method, url, headers: new Headers(headers), body, idempotent, skipAuth, retryPolicy, requestOptions });
    for (const executor of [sdk, rebuilding]) {
      const error = await failure(uploads(api, { executor }).download(BLOB_PATH));
      expect(error).toMatchObject({ code: "usage", retryable: false, message: "The default executor sends no downloads" });
      expect(error.hint).toContain("executor of your own");
    }
    expect(api.seen).toHaveLength(0);
  });

  it("fetches a same-origin Disk redirect without the credential, and never resends an unparsable Location", async () => {
    let api = await serve(redirectTo(`/999/rails/active_storage/disk/${SECRET}/q3.pdf`), file200("DISK", "text/plain"));
    expect(await text(await uploads(api).download(BLOB_PATH))).toBe("DISK");
    expect(api.seen).toHaveLength(2);
    expect(api.seen[0]!.headers.authorization).toBe("Bearer test-token");
    expect(api.seen[1]!.headers.authorization).toBeUndefined();

    api = await serve(redirectTo("https://%zz"), file200("WRONG", "text/plain"));
    const error = await failure(uploads(api).download(BLOB_PATH));
    expect(error).toMatchObject({ code: "api_error", retryable: false, httpStatus: 302 });
    expect(api.seen).toHaveLength(1);
  });

  it("refuses the answer of a fetch option that followed hop 1's redirect itself", async () => {
    const api = await serve(redirectTo("/session/new"), file200("<h1>Sign in</h1>", "text/html"));
    const following: typeof fetch = (input) => {
      const request = input as Request;
      return fetch(request.url, { headers: request.headers });
    };
    const error = await failure(uploads(api, { fetch: following }).download(BLOB_PATH));
    expect(error).toMatchObject({ code: "usage", retryable: false });
    expect(rendered(error)).not.toContain("session");
    expect(api.seen).toHaveLength(2);
  });

  it("ends hop 1's timeout once a 2xx's headers have come, and holds an error's body to it", async () => {
    let api = await serve((_req, res) => {
      res.writeHead(200, { "Content-Type": "text/plain" });
      res.write("slow ");
      setTimeout(() => res.end("body"), 300);
    });
    const result = await uploads(api, { requestTimeoutMs: 100 }).download("/999/files/notes");
    expect(await text(result)).toBe("slow body");

    api = await serve((_req, res) => {
      res.writeHead(500, { "Content-Type": "application/json", "Content-Length": "100" });
      res.write('{"error":');
    });
    const started = performance.now();
    await failure(uploads(api, { requestTimeoutMs: 100 }).download("/999/files/notes"));
    expect(performance.now() - started).toBeLessThan(2000);
  });

  it("rejects with the caller's reason when cancelled while an error body is read", async () => {
    const controller = new AbortController();
    const api = await serve((_req, res) => {
      res.writeHead(404, { "Content-Type": "application/json", "Content-Length": "100" });
      res.write('{"error":');
      setTimeout(() => controller.abort(new Error("stop")), 50);
    });
    const error = await uploads(api).download("/999/files/a", { signal: controller.signal }).catch((e: unknown) => e);
    expect(error).toBe(controller.signal.reason);
  });

  it("honours Retry-After at a resent status, each attempt with its own deadline", async () => {
    const storage = await serve(file200("FILE", "text/plain"));
    const api = await serve(status(502, { "Retry-After": "1" }), redirectTo(`${storage.origin}/k`));
    const started = performance.now();
    expect(await text(await uploads(api, { requestTimeoutMs: 300 }).download(BLOB_PATH))).toBe("FILE");
    expect(performance.now() - started).toBeGreaterThanOrEqual(900);
    expect(api.seen).toHaveLength(2);
  });

  it("never waits less than asked for a Retry-After past setTimeout's range", async () => {
    const controller = new AbortController();
    const api = await serve(status(503, { "Retry-After": "3000000" }), file200("early", "text/plain"));
    const pending = uploads(api).download("/999/files/a", { signal: controller.signal }).catch((e: unknown) => e);
    setTimeout(() => controller.abort(new Error("stop")), 300);
    expect(await pending).toBe(controller.signal.reason);
    expect(api.seen).toHaveLength(1);
  });

  it("takes hop 1's listener off the caller's signal once a direct 2xx's body ends", async () => {
    const api = await serve(file200("one", "text/plain"), file200("two", "text/plain"));
    const controller = new AbortController();
    let listeners = 0;
    const add = controller.signal.addEventListener.bind(controller.signal);
    const remove = controller.signal.removeEventListener.bind(controller.signal);
    controller.signal.addEventListener = ((...args: Parameters<typeof add>) => {
      listeners++;
      add(...args);
    }) as typeof add;
    controller.signal.removeEventListener = ((...args: Parameters<typeof remove>) => {
      listeners--;
      remove(...args);
    }) as typeof remove;
    expect(await text(await uploads(api).download("/999/files/a", { signal: controller.signal }))).toBe("one");
    expect(listeners).toBe(0);
    const result = await uploads(api).download("/999/files/b", { signal: controller.signal });
    await result.body.cancel();
    expect(listeners).toBe(0);
  });

  it("bounds hop 1 by the client's timeout until its headers come, and renders no URL when it fails", async () => {
    const storage = await serve(file200("ok", "text/plain"), file200("direct", "text/plain"));
    let api = await serve(never, redirectTo(`${storage.origin}/k`));
    let recorded = recordingHooks();
    await text(await uploads(api, { requestTimeoutMs: 100, hooks: recorded.hooks }).download(BLOB_PATH));
    expect(api.seen).toHaveLength(2);
    expect(recorded.retries()).toBe(1);

    // With one attempt, the timeout is the error: network, retryable, origin alone.
    api = await serve(never);
    let error = await failure(uploads(api, { requestTimeoutMs: 100, enableRetry: false }).download(`${BLOB_PATH}?sig=${SECRET}`));
    expect(error).toMatchObject({ code: "network", retryable: true });
    expect(rendered(error)).not.toContain(SECRET);
    expect(rendered(error)).not.toContain("eyJfcmFpbHMi");

    // A direct 2xx's body outlives the timeout.
    api = await serve((_req, res) => {
      res.writeHead(200, { "Content-Type": "text/plain" });
      res.write("slow ");
      setTimeout(() => res.end("body"), 300);
    });
    expect(await text(await uploads(api, { requestTimeoutMs: 100 }).download("/999/files/notes"))).toBe("slow body");

    // A dial failure renders none of the path or query either, and is resent.
    const closed = await serve();
    await closers.pop()!();
    recorded = recordingHooks();
    error = await failure(uploads(closed, { hooks: recorded.hooks }).download(`${BLOB_PATH}?sig=${SECRET}`));
    expect(error.code).toBe("network");
    expect(recorded.retries()).toBe(2);
    const all = [rendered(error), ...recorded.errors, ...recorded.urls].join("\n");
    expect(all).not.toContain(SECRET);
    expect(all).not.toContain("eyJfcmFpbHMi");
  });

  it("bounds hop 2 wherever no bytes move, never counting time between reads", async () => {
    const stall = 150;
    // Headers and part of the body, then nothing.
    const storage = await serve((_req, res) => {
      res.writeHead(200, { "Content-Length": "100" });
      res.write("partial");
    });
    let api = await serve(redirectTo(`${storage.origin}/k?X-Amz-Signature=${SECRET}`));
    const result = await uploads(api, {}, { stallTimeoutMs: stall }).download(BLOB_PATH);
    expect(result.contentLength).toBe(100);
    // Time between reads is the caller's: well past the bound, the bytes are still there.
    await new Promise((resolve) => setTimeout(resolve, 3 * stall));
    const reader = result.body.getReader();
    const first = await reader.read();
    expect(new TextDecoder().decode(first.value)).toBe("partial");
    const start = performance.now();
    const error = await failure(reader.read());
    expect(error).toMatchObject({ code: "network", retryable: true });
    expect(error.message).toContain("reading the file from the storage service");
    expect(performance.now() - start).toBeLessThan(20 * stall);
    expect(rendered(error)).not.toContain(SECRET);

    // No answer at all fails the call itself, naming the wait, and is not resent.
    const silent = await serve(never);
    api = await serve(redirectTo(`${silent.origin}/k?X-Amz-Signature=${SECRET}`));
    const silentError = await failure(uploads(api, {}, { stallTimeoutMs: stall }).download(BLOB_PATH));
    expect(silentError).toMatchObject({ code: "network", retryable: true });
    expect(silentError.message).toContain("waiting for the storage service to answer");
    expect(rendered(silentError)).not.toContain(SECRET);
    expect(silent.seen).toHaveLength(1);
  });

  it("bounds a stalled hop-2 read on a replaced global fetch whose stream ignores the abort", async () => {
    const stall = 100;
    const storage = "https://storage.example.test";
    const api = await serve(redirectTo(`${storage}/k?X-Amz-Signature=${SECRET}`));
    const original = globalThis.fetch;
    const spy = vi.spyOn(globalThis, "fetch").mockImplementation((input, init) => {
      const url = input instanceof Request ? input.url : String(input);
      if (!url.startsWith(`${storage}/`)) return original(input, init);
      // A synthetic stream: part of the file, then nothing, deaf to the fetch's signal.
      const body = new ReadableStream<Uint8Array>({
        start: (controller) => controller.enqueue(new TextEncoder().encode("partial")),
      });
      return Promise.resolve(new Response(body, { status: 200 }));
    });
    try {
      const result = await uploads(api, {}, { stallTimeoutMs: stall }).download(BLOB_PATH);
      const reader = result.body.getReader();
      expect(new TextDecoder().decode((await reader.read()).value)).toBe("partial");
      const error = await failure(reader.read());
      expect(error).toMatchObject({ code: "network", retryable: true });
      expect(error.message).toContain("reading the file from the storage service");
      expect(rendered(error)).not.toContain(SECRET);
    } finally {
      spy.mockRestore();
    }
  });

  it("ends a read of hop 1's direct 2xx on the caller's cancel, under a fetch whose stream ignores the abort", async () => {
    const api = await serve();
    const deaf: typeof fetch = async () =>
      new Response(new ReadableStream<Uint8Array>({ start: (c) => c.enqueue(new TextEncoder().encode("partial")) }), { status: 200 });
    const controller = new AbortController();
    const result = await uploads(api, { fetch: deaf }).download(BLOB_PATH, { signal: controller.signal });
    const reader = result.body.getReader();
    await reader.read();
    const reason = new Error("caller cancelled");
    setTimeout(() => controller.abort(reason), 20);
    await expect(reader.read()).rejects.toBe(reason);
  });

  it("maps a failed read of hop 1's direct 2xx to a network error naming the origin alone", async () => {
    const api = await serve();
    const failing: typeof fetch = async (input) => {
      const url = (input as Request).url;
      const body = new ReadableStream<Uint8Array>({
        pull: (controller) => controller.error(new Error(`reset reading ${url}?sig=${SECRET}`)),
      });
      return new Response(body, { status: 200 });
    };
    const result = await uploads(api, { fetch: failing }).download(BLOB_PATH);
    const error = await failure(new Response(result.body).text());
    expect(error).toMatchObject({ code: "network", retryable: true });
    expect(rendered(error)).not.toContain(SECRET);
    expect(rendered(error)).not.toContain("active_storage");
  });

  it("rejects a read with the caller's reason when cancelled mid-body", async () => {
    const storage = await serve((_req, res) => {
      res.writeHead(200);
      res.flushHeaders();
    });
    const api = await serve(redirectTo(`${storage.origin}/k`));
    const controller = new AbortController();
    const result = await uploads(api).download(BLOB_PATH, { signal: controller.signal });
    setTimeout(() => controller.abort(), 50);
    const error = await new Response(result.body).text().then(
      () => expect.unreachable("expected the read to fail"),
      (e: unknown) => e,
    );
    expect(error).toBe(controller.signal.reason);
  });

  it("reports an unknown length for a content-encoded answer, and decodes it", async () => {
    const zipped = gzipSync("hello hello hello");
    const storage = await serve((_req, res) => {
      res.writeHead(200, { "Content-Encoding": "gzip", "Content-Length": String(zipped.byteLength) }).end(zipped);
    });
    const api = await serve(redirectTo(`${storage.origin}/k`));
    const result = await uploads(api).download(BLOB_PATH);
    expect(result.contentLength).toBe(-1);
    expect(await text(result)).toBe("hello hello hello");
  });

  it("refuses an opaque redirect (a browser's) as usage naming the server runtime", async () => {
    const api = await serve();
    const opaque = () => {
      const response = new Response(null, { status: 200 });
      Object.defineProperty(response, "type", { value: "opaqueredirect" });
      return Promise.resolve(response);
    };
    const error = await failure(uploads(api, { fetch: opaque }, { serverRuntime: false }).download(BLOB_PATH));
    expect(error.code).toBe("usage");
    expect(error.message).toContain("server runtime");
  });

  it("names the file by the URL's last path segment, percent-decoded", () => {
    const origin = "https://fizzy.example";
    for (const [raw, want] of [
      ["/1/rails/active_storage/blobs/redirect/s/a%20b.png?disposition=attachment", "a b.png"],
      ["/", "download"],
      ["https://x/y/", "y"],
      ["/1/export.zip", "export.zip"],
      ["/1/bad%zzname", "bad%zzname"],
      ["/1/s/%2e%2e%2fetc%2fpasswd", "download"],
      ["/1/s/a%5Cb", "download"],
      // WHATWG URL parsing removes a ".." segment before the request is sent,
      // so "/1/s/.." requests (and names) "/1/".
      ["/1/s/..", "1"],
    ] as const) {
      expect(filenameFromURL(downloadURL(raw, origin)), raw).toBe(want);
    }
  });
});
