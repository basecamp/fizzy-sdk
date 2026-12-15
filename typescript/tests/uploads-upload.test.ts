/**
 * uploads.upload (README "Uploads"): hash, CreateDirectUpload, then a PUT of
 * the bytes to the direct_upload.url the create answered, the "storage hop".
 *
 * Against real HTTP servers on 127.0.0.1, not an interceptor, so what is
 * asserted is what crossed the wire: framing (Content-Length, never chunked),
 * and which credentials and headers the PUT carried.
 */
import { createServer, type IncomingHttpHeaders, type Server } from "node:http";
import { createHash } from "node:crypto";
import type { AddressInfo } from "node:net";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { createFizzyClient, type FizzyClientOptions } from "../src/client.js";
import { CookieAuth } from "../src/auth/cookie-auth.js";
import { FizzyError } from "../src/errors.js";
import type { FizzyHooks } from "../src/hooks.js";
import type { RequestExecutor } from "../src/executor.js";
import { contentMD5 } from "../src/md5.js";
import {
  UPLOAD_HINTS,
  UploadedFile,
  UploadsService,
  contentTypeForFilename,
  type UploadSource,
} from "../src/services/uploads-extensions.js";

const TEXT = "hello upload";
const MD5 = "u5DT3gEmPtJ7lZyy7/An+Q==";
const EMPTY_MD5 = "1B2M2Y8AsgTpgAmY7PhCfg==";
const SECRET = "SECRETSIG";
const SIGNED_PATH = `/bucket/key?X-Amz-Algorithm=AWS4&X-Amz-Signature=${SECRET}`;

interface Seen {
  method: string;
  path: string;
  headers: IncomingHttpHeaders;
  body: Buffer;
}

interface Answer {
  status: number;
  headers?: Record<string, string>;
  body?: string;
  /** Drop the connection instead of answering. */
  destroy?: boolean;
}

interface Host {
  origin: string;
  seen: Seen[];
  /** Answers to PUTs (and any non-create request), in order; 204 once empty. */
  puts: Answer[];
  /** The create's answer; a function of this host's origin. */
  create: (origin: string) => Answer;
  /** Answer a PUT whose body's MD5 isn't its Content-MD5 with 422, as Disk does (S3: 400 BadDigest). */
  verify?: boolean;
}

const servers: Server[] = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => { s.closeAllConnections(); s.close(r); })));
});

function directUpload(url: string, extra: Record<string, unknown> = {}, size = 12, md5 = MD5) {
  return {
    id: "blob-1",
    key: "k1",
    filename: "logo.png",
    content_type: "image/png",
    byte_size: size,
    checksum: md5,
    direct_upload: {
      url,
      headers: {
        "Content-Type": "image/png",
        "Content-MD5": md5,
        "Content-Disposition": 'inline; filename="logo.png"',
        "x-amz-meta-custom_key": "v1",
      },
    },
    signed_id: "signed-123",
    attachable_sgid: "sgid-456",
    ...extra,
  };
}

const json = (value: unknown, status = 200): Answer => ({
  status,
  headers: { "Content-Type": "application/json" },
  body: JSON.stringify(value),
});

async function listen(create: Host["create"] = (o) => json(directUpload(`${o}/rails/active_storage/disk/TOKEN123/logo.png`))): Promise<Host> {
  const host: Host = { origin: "", seen: [], puts: [], create };
  const server = createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on("data", (c: Buffer) => chunks.push(c));
    req.on("end", () => {
      host.seen.push({ method: req.method!, path: req.url!, headers: req.headers, body: Buffer.concat(chunks) });
      const body = Buffer.concat(chunks);
      const answer = req.method === "POST" && req.url!.endsWith("/rails/active_storage/direct_uploads")
        ? host.create(host.origin)
        : host.puts.shift() ??
          (host.verify && createHash("md5").update(body).digest("base64") !== req.headers["content-md5"] ? { status: 422 } : { status: 204 });
      if (answer.destroy) {
        req.socket.destroy();
        return;
      }
      res.writeHead(answer.status, answer.headers ?? {});
      res.end(answer.body ?? "");
    });
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  host.origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  return host;
}

const bytes = () => new TextEncoder().encode(TEXT);

function chunkedStream(text: string, chunk = 5): () => ReadableStream<Uint8Array> {
  return () => {
    const all = new TextEncoder().encode(text);
    let at = 0;
    return new ReadableStream<Uint8Array>({
      pull(controller) {
        if (at >= all.length) return controller.close();
        controller.enqueue(all.slice(at, at + chunk));
        at += chunk;
      },
    });
  };
}

function client(api: Host, options: Partial<FizzyClientOptions> = {}) {
  return createFizzyClient({
    accessToken: "test-token",
    baseUrl: `${api.origin}/999`,
    ...options,
  } as FizzyClientOptions);
}

/** Everything a caller, a log or a hook could render of an error. */
function renderings(err: unknown): string {
  const parts: string[] = [];
  let at: unknown = err;
  for (let depth = 0; at !== undefined && at !== null && depth < 8; depth++) {
    parts.push(String(at));
    if (at instanceof Error) parts.push(at.message, at.stack ?? "");
    try { parts.push(JSON.stringify(at)); } catch { /* circular */ }
    if (at instanceof FizzyError) parts.push(at.hint ?? "", at.body ?? "");
    at = (at as { cause?: unknown }).cause;
  }
  return parts.join("\n");
}

async function caught(promise: Promise<unknown>): Promise<FizzyError> {
  const err = await promise.then(() => undefined, (e: unknown) => e);
  expect(err).toBeInstanceOf(FizzyError);
  return err as FizzyError;
}

const puts = (host: Host) => host.seen.filter((s) => s.method === "PUT");

describe("uploads.upload", () => {
  let api: Host;
  beforeEach(async () => {
    api = await listen();
  });

  it("hashes, creates with the checksum, then PUTs exactly the answered headers, Content-Length and User-Agent", async () => {
    const file = await client(api).uploads.upload(bytes(), { filename: "logo.png" });

    expect(api.seen.map((s) => `${s.method} ${s.path}`)).toEqual([
      "POST /999/rails/active_storage/direct_uploads",
      "PUT /rails/active_storage/disk/TOKEN123/logo.png",
    ]);
    expect(JSON.parse(api.seen[0]!.body.toString())).toEqual({
      blob: { filename: "logo.png", content_type: "image/png", byte_size: 12, checksum: MD5 },
    });
    const put = api.seen[1]!;
    expect(put.body.toString()).toBe(TEXT);
    const { "user-agent": userAgent, ...rest } = put.headers;
    expect(userAgent).toMatch(/^fizzy-sdk-ts\//);
    // Node's fetch adds only its own transport headers beside ours.
    const own = Object.fromEntries(Object.entries(rest).filter(([name]) => !["host", "connection", "accept", "accept-language", "sec-fetch-mode", "accept-encoding"].includes(name)));
    expect(own).toEqual({
      "content-type": "image/png",
      "content-md5": MD5,
      "content-disposition": 'inline; filename="logo.png"',
      "x-amz-meta-custom_key": "v1",
      "content-length": "12",
    });
    expect(put.headers["transfer-encoding"]).toBeUndefined();

    expect(file).toBeInstanceOf(UploadedFile);
    expect({ ...file }).toEqual({
      signedId: "signed-123",
      attachableSgid: "sgid-456",
      filename: "logo.png",
      contentType: "image/png",
      byteSize: 12,
    });
    expect(file.richTextTag()).toBe('<action-text-attachment sgid="sgid-456"></action-text-attachment>');
  });

  it("builds the PUT with credentials omitted and redirects manual, for a browser's sake too", async () => {
    const platform = globalThis.fetch;
    const built: Request[] = [];
    globalThis.fetch = (input: RequestInfo | URL, init?: RequestInit) => {
      if (input instanceof Request) built.push(input);
      return platform(input, init);
    };
    try {
      await client(api).uploads.upload(bytes(), { filename: "logo.png" });
    } finally {
      globalThis.fetch = platform;
    }
    const put = built.find((r) => r.method === "PUT")!;
    expect(put.credentials).toBe("omit");
    expect(put.redirect).toBe("manual");
    expect(puts(api)).toHaveLength(1);
  });

  it.each<[string, () => UploadSource]>([
    ["a Uint8Array", () => bytes()],
    ["an ArrayBuffer", () => bytes().buffer],
    ["a Blob", () => new Blob([bytes()])],
    ["a File", () => new File([bytes()], "logo.png")],
    ["a stream factory", () => ({ stream: chunkedStream(TEXT), size: 12 })],
  ])("sends %s with its exact Content-Length, never chunked", async (_label, source) => {
    await client(api).uploads.upload(source(), { filename: "logo.png" });
    const put = puts(api)[0]!;
    expect(put.headers["content-length"]).toBe("12");
    expect(put.headers["transfer-encoding"]).toBeUndefined();
    expect(put.body.toString()).toBe(TEXT);
    expect(put.headers["content-md5"]).toBe(MD5);
    expect(JSON.parse(api.seen[0]!.body.toString()).blob.checksum).toBe(MD5);
  });

  it.each<[string, () => UploadSource]>([
    ["bytes", () => new Uint8Array(0)],
    ["a stream", () => ({ stream: chunkedStream(""), size: 0 })],
  ])("uploads an empty file from %s, with Content-Length: 0", async (_label, source) => {
    api.create = (o) => json(directUpload(`${o}/rails/active_storage/disk/T/empty.txt`, {}, 0, EMPTY_MD5));
    const progress: [number, number][] = [];
    const file = await client(api).uploads.upload(source(), { filename: "empty.txt", onProgress: (s, t) => progress.push([s, t]) });
    expect(JSON.parse(api.seen[0]!.body.toString()).blob).toMatchObject({ byte_size: 0, checksum: EMPTY_MD5, content_type: "text/plain" });
    const put = puts(api)[0]!;
    expect(put.headers["content-length"]).toBe("0");
    expect(put.headers["transfer-encoding"]).toBeUndefined();
    expect(put.body.length).toBe(0);
    expect(file.byteSize).toBe(0);
    expect(progress).toEqual([[0, 0]]);
  });

  describe("sends no credential to direct_upload.url, on the API's own origin too", () => {
    it("under bearer auth", async () => {
      await client(api).uploads.upload(bytes(), { filename: "logo.png" });
      expect(api.seen[0]!.headers.authorization).toBe("Bearer test-token");
      expect(puts(api)[0]!.headers.authorization).toBeUndefined();
      expect(puts(api)[0]!.headers.cookie).toBeUndefined();
    });

    it("under cookie auth", async () => {
      await client(api, { accessToken: undefined, auth: new CookieAuth("session_token=SESSION") }).uploads.upload(bytes(), { filename: "logo.png" });
      expect(api.seen[0]!.headers.cookie).toBe("session_token=SESSION");
      expect(puts(api)[0]!.headers.cookie).toBeUndefined();
      expect(puts(api)[0]!.headers.authorization).toBeUndefined();
    });

    it("under an app executor, which is handed the create alone", async () => {
      const handed: string[] = [];
      const executor: RequestExecutor = async (request) => {
        handed.push(`${request.method} ${new URL(request.url).pathname}`);
        // An app executor authenticates whatever it sends.
        const headers = new Headers(request.headers);
        headers.set("Authorization", "Bearer APP-TOKEN");
        const body = request.body ? await new Response(request.body.stream as never).text().catch(() => undefined) : undefined;
        return fetch(request.url, { method: request.method, headers, body: body ?? null });
      };
      await client(api, { accessToken: undefined, executor }).uploads.upload(bytes(), { filename: "logo.png" });
      expect(handed).toEqual(["POST /999/rails/active_storage/direct_uploads"]);
      expect(api.seen[0]!.headers.authorization).toBe("Bearer APP-TOKEN");
      expect(puts(api)).toHaveLength(1);
      expect(puts(api)[0]!.headers.authorization).toBeUndefined();
    });

    it("never on the client's own fetch, where an app adds credentials", async () => {
      const through: string[] = [];
      const appFetch = (request: Request) => {
        through.push(request.method);
        request.headers.set("X-App-Credential", "APP");
        return globalThis.fetch(request);
      };
      await client(api, { fetch: appFetch }).uploads.upload(bytes(), { filename: "logo.png" });
      expect(through).toEqual(["POST"]);
      expect(puts(api)[0]!.headers["x-app-credential"]).toBeUndefined();
    });

    it("never with the caller's request-option headers or configure, which reach the create", async () => {
      let configured = 0;
      await client(api).uploads.upload(bytes(), { filename: "logo.png" }, {
        headers: { "X-Caller-Secret": "CALLER" },
        configure: (request) => {
          configured++;
          request.headers.set("X-Configured", "yes");
          return request;
        },
      });
      expect(api.seen[0]!.headers["x-caller-secret"]).toBe("CALLER");
      expect(api.seen[0]!.headers["x-configured"]).toBe("yes");
      expect(configured).toBe(1);
      expect(puts(api)[0]!.headers["x-caller-secret"]).toBeUndefined();
      expect(puts(api)[0]!.headers["x-configured"]).toBeUndefined();
    });
  });

  it("sends a foreign https-less localhost URL's PUT to that host alone", async () => {
    const storage = await listen();
    api.create = () => json(directUpload(`${storage.origin}${SIGNED_PATH}`));
    await client(api).uploads.upload(bytes(), { filename: "logo.png" });
    expect(puts(api)).toHaveLength(0);
    expect(storage.seen.map((s) => s.method)).toEqual(["PUT"]);
    expect(storage.seen[0]!.path).toBe(SIGNED_PATH);
    expect(storage.seen[0]!.headers.authorization).toBeUndefined();
  });

  it("skips Host, Content-Length, Transfer-Encoding and Connection from the answered headers", async () => {
    api.create = (o) => json(directUpload(`${o}/x`, {
      direct_upload: {
        url: `${o}/x`,
        headers: { "Content-MD5": MD5, Host: "evil.example", "Content-Length": "999", "Transfer-Encoding": "chunked", Connection: "close" },
      },
    }));
    await client(api).uploads.upload(bytes(), { filename: "logo.png" });
    const put = puts(api)[0]!;
    expect(put.headers.host).toBe(new URL(api.origin).host);
    expect(put.headers["content-length"]).toBe("12");
    expect(put.headers["transfer-encoding"]).toBeUndefined();
  });

  describe("does not follow a redirect from direct_upload.url", () => {
    it.each([301, 302, 303, 307, 308])("refuses a %d as api_error, never dialling Location", async (status) => {
      const foreign = await listen();
      api.puts = [{ status, headers: { Location: `${foreign.origin}/elsewhere` } }];
      const err = await caught(client(api).uploads.upload(bytes(), { filename: "logo.png" }));
      expect(err.code).toBe("api_error");
      expect(err.httpStatus).toBe(status);
      expect(puts(api)).toHaveLength(1);
      expect(foreign.seen).toHaveLength(0);
    });
  });

  describe("refuses a direct_upload.url before sending anything to it", () => {
    it.each([
      ["plain http off localhost", "http://storage.example.test/bucket/key?X-Amz-Signature=SECRETSIG", "usage"],
      ["a userinfo", "https://user:SECRETSIG@storage.example.test/bucket/key", "usage"],
      ["a userinfo on localhost", "http://user:SECRETSIG@127.0.0.1:1/bucket/key", "usage"],
      ["a relative URL", "/rails/active_storage/disk/SECRETSIG/logo.png", "usage"],
      ["another scheme", "ftp://storage.example.test/SECRETSIG", "usage"],
    ])("%s, as usage naming direct_upload.url and at most its origin", async (_label, url) => {
      api.create = () => json(directUpload(url));
      const err = await caught(client(api).uploads.upload(bytes(), { filename: "logo.png" }));
      expect(err.code).toBe("usage");
      expect(err.message).toContain("direct_upload.url");
      expect(renderings(err)).not.toContain(SECRET);
      expect(api.seen.map((s) => s.method)).toEqual(["POST"]);
    });

    it("allows plain http to a host the client's base-URL policy allows", async () => {
      api.create = (o) => json(directUpload(`${o.replace("127.0.0.1", "localhost")}/x`));
      await client(api).uploads.upload(bytes(), { filename: "logo.png" });
      expect(puts(api)).toHaveLength(1);
    });

    it("allows plain http to the client's development hosts, and still refuses an unlisted host before any PUT", async () => {
      // The dev host doesn't resolve here: the platform fetch the PUT goes on
      // answers it, and passes everything else (the create) through.
      const platformFetch = globalThis.fetch;
      const storagePuts: string[] = [];
      const spy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
        const request = new Request(input, init);
        if (new URL(request.url).hostname !== "storage.dev.test") return platformFetch(request);
        storagePuts.push(`${request.method} ${request.url}`);
        return new Response(null, { status: 204 });
      });
      try {
        const devClient = client(api, { developmentHttpHosts: ["Storage.Dev.Test"] });

        api.create = () => json(directUpload("http://storage.dev.test:3006/bucket/key"));
        await devClient.uploads.upload(bytes(), { filename: "logo.png" });
        expect(storagePuts).toEqual(["PUT http://storage.dev.test:3006/bucket/key"]);

        api.create = () => json(directUpload(`http://unlisted.dev.test:3006${SIGNED_PATH}`));
        const err = await caught(devClient.uploads.upload(bytes(), { filename: "logo.png" }));
        expect(err.code).toBe("usage");
        expect(err.message).toContain("direct_upload.url");
        expect(renderings(err)).not.toContain(SECRET);
        expect(storagePuts).toHaveLength(1);
        expect(api.seen.map((s) => s.method)).toEqual(["POST", "POST"]);
      } finally {
        spy.mockRestore();
      }
    });
  });

  describe("refuses a create answer it can't PUT from, as api_error before any PUT", () => {
    const base = directUpload("https://storage.example.test/x");
    it.each<[string, unknown]>([
      ["no direct_upload.url", { ...base, direct_upload: { url: "", headers: {} } }],
      ["a non-string direct_upload.url", { ...base, direct_upload: { url: 7, headers: {} } }],
      ["no direct_upload", { ...base, direct_upload: undefined }],
      ["no signed_id", { ...base, signed_id: "" }],
      ["no attachable_sgid", { ...base, attachable_sgid: null }],
      ["non-object headers", { ...base, direct_upload: { url: "https://storage.example.test/x", headers: "x" } }],
      ["a non-string header", { ...base, direct_upload: { url: "https://storage.example.test/x", headers: { "Content-MD5": 1 } } }],
      ["an unsendable header", { ...base, direct_upload: { url: "https://storage.example.test/x", headers: { "Content-MD5": "a\nb" } } }],
      ["an array", [base]],
      ["null", null],
    ])("%s", async (_label, answer) => {
      api.create = () => json(answer);
      const err = await caught(client(api).uploads.upload(bytes(), { filename: "logo.png" }));
      expect(err.code).toBe("api_error");
      expect(api.seen.map((s) => s.method)).toEqual(["POST"]);
    });
  });

  describe("never renders the signed URL", () => {
    it("in a refused PUT's error, its hooks or its logs, and maps the status with a hint", async () => {
      api.create = (o) => json(directUpload(`${o}${SIGNED_PATH}`));
      // An S3 error document can echo the signed request.
      api.puts = [{ status: 403, headers: { "Content-Type": "application/xml" }, body: `<Error><Code>SignatureDoesNotMatch</Code><Message>${SECRET}</Message></Error>` }];
      const events: string[] = [];
      const record = (name: string) => (...args: unknown[]) => { events.push(name + " " + JSON.stringify(args, (_k, v) => (v instanceof Error ? renderings(v) : v))); };
      const hooks: FizzyHooks = {
        onOperationStart: record("onOperationStart"),
        onOperationEnd: record("onOperationEnd"),
        onRequestStart: record("onRequestStart"),
        onRequestEnd: record("onRequestEnd"),
        onRetry: record("onRetry"),
      };
      const err = await caught(client(api, { hooks }).uploads.upload(bytes(), { filename: "logo.png" }));
      expect(err.code).toBe("forbidden");
      expect(err.httpStatus).toBe(403);
      expect(err.hint).toBe(UPLOAD_HINTS[403]);
      expect(err.message).toContain(api.origin);
      expect(renderings(err)).not.toContain(SECRET);
      expect(renderings(err)).not.toContain("X-Amz");
      // Request hooks saw the create alone; nothing saw the URL.
      expect(events.filter((e) => e.startsWith("onRequestStart"))).toHaveLength(1);
      expect(events.join("\n")).not.toContain(SECRET);
      expect(events.join("\n")).not.toContain("/bucket/key");
    });

    it("in a network failure's error, after its resends", async () => {
      // A port that refuses connections: the PUT fails before any answer.
      const dead = await listen();
      const deadOrigin = dead.origin;
      await new Promise((r) => { servers.splice(servers.indexOf(servers.at(-1)!), 1)[0]!.close(r); });
      api.create = () => json(directUpload(`${deadOrigin}${SIGNED_PATH}`));
      const service = new UploadsService(client(api).raw, undefined, undefined, `${api.origin}/999`, { retryBaseDelayMs: 1 });
      const err = await caught(service.upload(bytes(), { filename: "logo.png" }));
      expect(err.code).toBe("network");
      expect(err.message).toContain(deadOrigin);
      expect(renderings(err)).not.toContain(SECRET);
    });

    it.each<[number, string, string]>([
      [403, "forbidden", UPLOAD_HINTS[403]],
      [404, "not_found", UPLOAD_HINTS[404]],
      [422, "validation", UPLOAD_HINTS[422]],
    ])("maps %d to %s with its hint, and keeps no body", async (status, code, hint) => {
      api.puts = [{ status, headers: { "Content-Type": "application/json" }, body: JSON.stringify({ error: SECRET }) }];
      const err = await caught(client(api).uploads.upload(bytes(), { filename: "logo.png" }));
      expect(err.code).toBe(code);
      expect(err.hint).toBe(hint);
      expect(err.body).toBeUndefined();
      expect(renderings(err)).not.toContain(SECRET);
    });
  });

  describe("resends", () => {
    it.each<[string, () => UploadSource]>([
      ["bytes", () => bytes()],
      ["a Blob", () => new Blob([bytes()])],
      ["a stream factory", () => ({ stream: chunkedStream(TEXT), size: 12 })],
    ])("%s after a 503, from byte zero with identical bytes and headers", async (_label, source) => {
      api.puts = [{ status: 503, headers: { "Retry-After": "0" } }];
      await client(api).uploads.upload(source(), { filename: "logo.png" });
      const [first, second] = puts(api);
      expect(puts(api)).toHaveLength(2);
      expect(second!.body.equals(first!.body)).toBe(true);
      expect(second!.body.toString()).toBe(TEXT);
      expect(second!.headers).toEqual(first!.headers);
    });

    it.each([429, 502, 503, 504])("on %d, up to the client's attempt cap of three", async (status) => {
      api.puts = [{ status, headers: { "Retry-After": "0" } }, { status, headers: { "Retry-After": "0" } }, { status, headers: { "Retry-After": "0" } }];
      const err = await caught(client(api).uploads.upload(bytes(), { filename: "logo.png" }));
      expect(err.httpStatus).toBe(status);
      expect(puts(api)).toHaveLength(3);
    });

    it("never on 500", async () => {
      api.puts = [{ status: 500 }];
      const err = await caught(client(api).uploads.upload(bytes(), { filename: "logo.png" }));
      expect(err.code).toBe("api_error");
      expect(puts(api)).toHaveLength(1);
    });

    it("once only, with retry disabled", async () => {
      api.puts = [{ status: 503, headers: { "Retry-After": "0" } }];
      const err = await caught(client(api, { enableRetry: false }).uploads.upload(bytes(), { filename: "logo.png" }));
      expect(err.httpStatus).toBe(503);
      expect(puts(api)).toHaveLength(1);
    });

    it("after a dropped connection", async () => {
      api.puts = [{ status: 0, destroy: true }];
      const service = new UploadsService(client(api).raw, undefined, undefined, `${api.origin}/999`, { retryBaseDelayMs: 1 });
      await service.upload(bytes(), { filename: "logo.png" });
      // The dropped attempt is recorded (its body arrived) before the drop.
      expect(puts(api).map((p) => p.body.toString())).toEqual([TEXT, TEXT]);
    });

    // Two seconds: longer than the first backoff (1s plus jitter), so only
    // the server's value accounts for the wait.
    it("honours Retry-After at a 503", async () => {
      api.puts = [{ status: 503, headers: { "Retry-After": "2" } }];
      const start = Date.now();
      await client(api).uploads.upload(bytes(), { filename: "logo.png" });
      expect(Date.now() - start).toBeGreaterThanOrEqual(1950);
      expect(puts(api)).toHaveLength(2);
    });

    it.each([
      // Each error carries the server's retryAfter, saturated.
      [503, "86400", 86400],
      [503, "99999999999", 2_147_483_647],
      [429, "1234567890123456789012345", 2_147_483_647],
      [429, "Fri, 31 Dec 9999 23:59:59 GMT", 2_147_483_647],
    ])("does not resend a %i whose Retry-After %s is past the ceiling", async (status, value, reported) => {
      api.puts = [{ status, headers: { "Retry-After": value } }];
      const started = Date.now();
      const error = await client(api).uploads.upload(bytes(), { filename: "logo.png" }).then(() => undefined, (e: unknown) => e);
      expect(Date.now() - started).toBeLessThan(2000);
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).httpStatus).toBe(status);
      expect((error as FizzyError).code).toBe(status === 429 ? "rate_limit" : "api_error");
      expect((error as FizzyError).retryAfter).toBe(reported);
      expect(puts(api)).toHaveLength(1);
    });

    it("never resends the create", async () => {
      api.create = () => ({ status: 503, headers: { "Retry-After": "0" } });
      const err = await caught(client(api).uploads.upload(bytes(), { filename: "logo.png" }));
      expect(err.httpStatus).toBe(503);
      expect(api.seen.map((s) => s.method)).toEqual(["POST"]);
    });

    it("sends the bytes as they were at the call, whatever the caller does to its array", async () => {
      const source = bytes();
      api.puts = [{ status: 503, headers: { "Retry-After": "0" } }];
      const pending = client(api).uploads.upload(source, { filename: "logo.png" });
      source.fill(0x41);
      await pending;
      expect(JSON.parse(api.seen[0]!.body.toString()).blob.checksum).toBe(MD5);
      expect(puts(api).map((p) => p.body.toString())).toEqual([TEXT, TEXT]);
    });
  });

  describe("a stream that changed since it was hashed", () => {
    it("of the same length is refused by the storage service, which checks its Content-MD5, and never resent", async () => {
      api.verify = true;
      let opened = 0;
      const stream = () => chunkedStream(opened++ === 0 ? TEXT : "HELLO UPLOAD")();
      const err = await caught(client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png" }));
      expect(err.httpStatus).toBe(422);
      expect(err.hint).toBe(UPLOAD_HINTS[422]);
      expect(puts(api).map((p) => p.body.toString())).toEqual(["HELLO UPLOAD"]);
    });

    it("of the same length on a resend is refused there too", async () => {
      api.verify = true;
      let opened = 0;
      const stream = () => chunkedStream(opened++ < 2 ? TEXT : "HELLO UPLOAD")();
      api.puts = [{ status: 503, headers: { "Retry-After": "0" } }];
      const err = await caught(client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png" }));
      expect(err.httpStatus).toBe(422);
      expect(err.hint).toBe(UPLOAD_HINTS[422]);
      expect(puts(api).map((p) => p.body.toString())).toEqual([TEXT, "HELLO UPLOAD"]);
    });

    it.each([["more", TEXT + "!"], ["fewer", "hello"]])("%s bytes than its size, before the create", async (_label, text) => {
      const err = await caught(client(api).uploads.upload({ stream: chunkedStream(text), size: 12 }, { filename: "logo.png" }));
      expect(err.code).toBe("usage");
      expect(err.message).toContain("its size says");
      expect(api.seen).toHaveLength(0);
    });

    it("ending short on the PUT's opening is usage, never resent", async () => {
      let opened = 0;
      const stream = () => chunkedStream(opened++ === 0 ? TEXT : TEXT.slice(0, 11))();
      const err = await caught(client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png" }));
      expect(err.code).toBe("usage");
      expect(err.message).toContain("its size says");
      expect(opened).toBe(2);
      expect(puts(api).filter((p) => p.body.length === 12)).toHaveLength(0);
    });

    it("ending short on a resend is usage, never resent again", async () => {
      let opened = 0;
      const stream = () => chunkedStream(opened++ < 2 ? TEXT : TEXT.slice(0, 11))();
      api.puts = [{ status: 503, headers: { "Retry-After": "0" } }];
      const err = await caught(client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png" }));
      expect(err.code).toBe("usage");
      expect(opened).toBe(3);
      expect(puts(api).map((p) => p.body.toString())).toEqual([TEXT]);
    });

    it("running longer on the PUT's opening sends exactly its size", async () => {
      let opened = 0;
      const stream = () => chunkedStream(opened++ === 0 ? TEXT : TEXT + "!!!", 5)();
      const seen: number[] = [];
      const file = await client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png", onProgress: (s) => seen.push(s) });
      expect(file.byteSize).toBe(12);
      expect(puts(api).map((p) => p.body.toString())).toEqual([TEXT]);
      expect(puts(api)[0]!.headers["content-length"]).toBe("12");
      expect(seen).toEqual([5, 10, 12]);
    });
  });

  it("refuses a create answer that isn't JSON with fixed text", async () => {
    api.create = () => ({ status: 200, headers: { "Content-Type": "application/json" }, body: `<html>${api.origin}${SIGNED_PATH}</html>` });
    const seen: unknown[] = [];
    const hooks: FizzyHooks = { onOperationEnd: (_info, result) => seen.push(result.error), onRequestEnd: (_info, result) => seen.push(result.error) };
    const err = await caught(client(api, { hooks }).uploads.upload(bytes(), { filename: "logo.png" }));
    expect(err.code).toBe("api_error");
    expect(renderings(err)).not.toContain("<html>");
    // The hooks still see the generated layer's decode error, as for every operation.
    expect(puts(api)).toHaveLength(0);
  });

  it("never renders a caller's stream error, while hashing or sending", async () => {
    const hashing = await caught(client(api).uploads.upload({ stream: () => new ReadableStream({ pull() { throw new Error("CALLERTEXT"); } }), size: 12 }, { filename: "logo.png" }));
    expect(hashing.code).toBe("usage");
    expect(renderings(hashing)).not.toContain("CALLERTEXT");
    let opened = 0;
    const late = () => {
      const n = opened++;
      return n < 2 ? chunkedStream(TEXT)() : new ReadableStream<Uint8Array>({ pull() { throw new Error("CALLERTEXT"); } });
    };
    api.puts = [{ status: 503, headers: { "Retry-After": "0" } }];
    const sending = await caught(client(api).uploads.upload({ stream: late, size: 12 }, { filename: "logo.png" }));
    expect(sending.code).toBe("usage");
    expect(renderings(sending)).not.toContain("CALLERTEXT");
    // The failed read is never resent: no fourth opening.
    expect(opened).toBe(3);
  });

  it("sends the bytes it hashed when the producer reuses its Buffer", async () => {
    // Chunks are views of one Buffer the producer rewrites once it has handed
    // them all over, as a pooled reader does; it pulls only when read.
    const stream = () => {
      const pool = Buffer.from("abcdef");
      let next = 0;
      return new ReadableStream<Uint8Array>(
        {
          pull(controller) {
            if (next === 6) {
              pool.write("XYZUVW");
              controller.close();
              return;
            }
            controller.enqueue(pool.subarray(next, next + 3));
            next += 3;
          },
        },
        { highWaterMark: 0 },
      );
    };
    // Resent once, so a fresh opening (not the one probed before the create) goes too.
    api.puts = [{ status: 503, headers: { "Retry-After": "0" } }];
    await client(api).uploads.upload({ stream, size: 6 }, { filename: "a.txt" });
    expect(puts(api).map((p) => p.body.toString())).toEqual(["abcdef", "abcdef"]);
  });

  it("refuses a second opening already at its end, before the create", async () => {
    let opened = 0;
    const stream = () => (opened++ === 0 ? chunkedStream(TEXT)() : new ReadableStream<Uint8Array>({ start: (c) => c.close() }));
    const err = await caught(client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png" }));
    expect(err.code).toBe("usage");
    expect(api.seen).toHaveLength(0);
  });

  it("is cancelled by the caller's signal while the second opening stalls before the create", async () => {
    const controller = new AbortController();
    let opened = 0;
    let cancelled = false;
    const stream = () => {
      if (opened++ === 0) return chunkedStream(TEXT)();
      // The probe's opening never yields; the hash is done, so abort now.
      setTimeout(() => controller.abort(new Error("stop")), 10);
      return new ReadableStream<Uint8Array>({
        pull: () => new Promise<void>(() => {}),
        cancel() {
          cancelled = true;
        },
      });
    };
    const err = await client(api)
      .uploads.upload({ stream, size: 12 }, { filename: "logo.png" }, { signal: controller.signal })
      .catch((e: unknown) => e);
    expect(err).toBe(controller.signal.reason);
    expect(cancelled).toBe(true);
    expect(api.seen).toHaveLength(0);
  });

  it("is cancelled by the caller's signal while hashing a stalled stream", async () => {
    const controller = new AbortController();
    let cancelled = false;
    const stream = () =>
      new ReadableStream<Uint8Array>({
        start: () => void setTimeout(() => controller.abort(new Error("stop")), 10),
        pull: () => new Promise<void>(() => {}),
        cancel() {
          cancelled = true;
        },
      });
    const err = await client(api)
      .uploads.upload({ stream, size: 12 }, { filename: "logo.png" }, { signal: controller.signal })
      .catch((e: unknown) => e);
    expect(err).toBe(controller.signal.reason);
    expect(cancelled).toBe(true);
    expect(api.seen).toHaveLength(0);
  });

  describe("is cancelled by the caller's signal while hashing a Blob", () => {
    const stalled = (onCancel: () => void, abort: () => void) => {
      const blob = new Blob([TEXT]);
      Object.defineProperty(blob, "stream", {
        value: () =>
          new ReadableStream<Uint8Array>({
            start: () => void setTimeout(abort, 10),
            pull: () => new Promise<void>(() => {}),
            cancel: onCancel,
          }),
      });
      return blob;
    };

    it("read as a stream, cancelling it", async () => {
      const controller = new AbortController();
      let cancelled = false;
      const blob = stalled(() => void (cancelled = true), () => controller.abort(new Error("stop")));
      const err = await client(api)
        .uploads.upload(blob, { filename: "logo.png" }, { signal: controller.signal })
        .catch((e: unknown) => e);
      expect(err).toBe(controller.signal.reason);
      expect(cancelled).toBe(true);
      expect(api.seen).toHaveLength(0);
    });

    it("read in slices where Blob has no stream()", async () => {
      const controller = new AbortController();
      const blob = new Blob([TEXT]);
      Object.defineProperty(blob, "stream", { value: undefined });
      Object.defineProperty(blob, "slice", {
        value: () => ({ arrayBuffer: () => new Promise<ArrayBuffer>(() => {}) }),
      });
      setTimeout(() => controller.abort(new Error("stop")), 10);
      const err = await client(api)
        .uploads.upload(blob, { filename: "logo.png" }, { signal: controller.signal })
        .catch((e: unknown) => e);
      expect(err).toBe(controller.signal.reason);
      expect(api.seen).toHaveLength(0);
    });
  });

  describe("an already-aborted signal", () => {
    it("reads nothing of a Blob without stream() and sends no request", async () => {
      const controller = new AbortController();
      controller.abort(new Error("stop"));
      let sliced = 0;
      const blob = new Blob([TEXT]);
      Object.defineProperty(blob, "stream", { value: undefined });
      Object.defineProperty(blob, "slice", { value: () => (sliced++, new Blob([TEXT])) });
      const err = await client(api).uploads.upload(blob, { filename: "logo.png" }, { signal: controller.signal }).catch((e: unknown) => e);
      expect(err).toBe(controller.signal.reason);
      expect(sliced).toBe(0);
      expect(api.seen).toHaveLength(0);
    });

    it("stops an empty Blob before the create", async () => {
      const controller = new AbortController();
      controller.abort(new Error("stop"));
      const err = await client(api).uploads.upload(new Blob([]), { filename: "empty.txt" }, { signal: controller.signal }).catch((e: unknown) => e);
      expect(err).toBe(controller.signal.reason);
      expect(api.seen).toHaveLength(0);
    });

    it("opens no stream", async () => {
      const controller = new AbortController();
      controller.abort(new Error("stop"));
      let opened = 0;
      const err = await client(api)
        .uploads.upload({ stream: () => (opened++, chunkedStream(TEXT)()), size: 12 }, { filename: "logo.png" }, { signal: controller.signal })
        .catch((e: unknown) => e);
      expect(err).toBe(controller.signal.reason);
      expect(opened).toBe(0);
      expect(api.seen).toHaveLength(0);
    });
  });

  it("stops an empty Blob aborted while it is hashed, before the create", async () => {
    const controller = new AbortController();
    const blob = new Blob([]);
    // An empty Blob whose (empty) read finishes just as the caller aborts.
    Object.defineProperty(blob, "stream", {
      value: () =>
        new ReadableStream<Uint8Array>(
          { pull: (c) => (c.close(), queueMicrotask(() => controller.abort(new Error("stop")))) },
          { highWaterMark: 0 },
        ),
    });
    const err = await client(api).uploads.upload(blob, { filename: "empty.txt" }, { signal: controller.signal }).catch((e: unknown) => e);
    expect(err).toBe(controller.signal.reason);
    expect(api.seen).toHaveLength(0);
  });

  describe("an empty stream source's second opening", () => {
    const empty = () => new ReadableStream<Uint8Array>({ start: (c) => (c.enqueue(new Uint8Array(0)), c.close()) });

    it("is refused before the create when it yields bytes", async () => {
      let opened = 0;
      const stream = () => (opened++ === 0 ? empty() : chunkedStream("x")());
      const err = await caught(client(api).uploads.upload({ stream, size: 0 }, { filename: "empty.txt" }));
      expect(err.code).toBe("usage");
      expect(api.seen).toHaveLength(0);
    });

    it("is refused before the create when its read fails, with fixed text", async () => {
      let opened = 0;
      const stream = () =>
        opened++ === 0 ? empty() : new ReadableStream<Uint8Array>({ pull() { throw new Error("CALLERTEXT"); }, cancel() { throw new Error("close failed"); } });
      const err = await caught(client(api).uploads.upload({ stream, size: 0 }, { filename: "empty.txt" }));
      expect(err.code).toBe("usage");
      expect(renderings(err)).not.toContain("CALLERTEXT");
      expect(api.seen).toHaveLength(0);
    });

    it("uploads when it is empty too, skipping empty chunks", async () => {
      api.puts = [{ status: 204 }];
      const file = await client(api).uploads.upload({ stream: empty, size: 0 }, { filename: "empty.txt" });
      expect(file.signedId).toBe("signed-123");
      expect(puts(api)).toHaveLength(1);
      expect(puts(api)[0]!.body.byteLength).toBe(0);
      expect(puts(api)[0]!.headers["content-length"]).toBe("0");
    });
  });

  describe("round 6: no source work after an abort, probes release and fix their errors", () => {
    it("copies no ArrayBuffer under an already-aborted signal", async () => {
      const controller = new AbortController();
      controller.abort(new Error("stop"));
      let sliced = 0;
      const buffer = new TextEncoder().encode(TEXT).buffer;
      Object.defineProperty(buffer, "slice", { value: () => (sliced++, new ArrayBuffer(0)) });
      const err = await client(api).uploads.upload(buffer, { filename: "logo.png" }, { signal: controller.signal }).catch((e: unknown) => e);
      expect(err).toBe(controller.signal.reason);
      expect(sliced).toBe(0);
      expect(api.seen).toHaveLength(0);
    });

    it("opens no second stream after an abort at the first one's end", async () => {
      const controller = new AbortController();
      // Aborted the moment the end-of-stream read lets go of its abort
      // listener: after that read, before anything else.
      let ended = false;
      const remove = controller.signal.removeEventListener.bind(controller.signal);
      Object.defineProperty(controller.signal, "removeEventListener", {
        value: (...args: Parameters<AbortSignal["removeEventListener"]>) => {
          remove(...args);
          if (ended && !controller.signal.aborted) controller.abort(new Error("stop"));
        },
      });
      let opened = 0;
      const stream = () => {
        opened++;
        let sent = false;
        return new ReadableStream<Uint8Array>(
          {
            pull(c) {
              if (sent) {
                c.close();
                ended = true;
                return;
              }
              sent = true;
              c.enqueue(new TextEncoder().encode(TEXT));
            },
          },
          { highWaterMark: 0 },
        );
      };
      const err = await client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png" }, { signal: controller.signal }).catch((e: unknown) => e);
      expect(err).toBe(controller.signal.reason);
      expect(opened).toBe(1);
      expect(api.seen).toHaveLength(0);
    });

    it("leaves an empty source's second opening unlocked, whether it is accepted or refused", async () => {
      const openings: ReadableStream<Uint8Array>[] = [];
      const empty = () => {
        const s = new ReadableStream<Uint8Array>({ start: (c) => c.close() });
        openings.push(s);
        return s;
      };
      await client(api).uploads.upload({ stream: empty, size: 0 }, { filename: "empty.txt" });
      expect(openings[1]!.locked).toBe(false);

      const refused: ReadableStream<Uint8Array>[] = [];
      const bytesLater = () => {
        const s = refused.length === 0 ? new ReadableStream<Uint8Array>({ start: (c) => c.close() }) : chunkedStream("x")();
        refused.push(s);
        return s;
      };
      const err = await caught(client(api).uploads.upload({ stream: bytesLater, size: 0 }, { filename: "empty.txt" }));
      expect(err.code).toBe("usage");
      expect(refused[1]!.locked).toBe(false);
    });

    for (const size of [0, 12]) {
      it(`maps a probe read throwing a FizzyError to fixed usage text (size ${size})`, async () => {
        let opened = 0;
        const stream = () =>
          opened++ === 0
            ? size === 0
              ? new ReadableStream<Uint8Array>({ start: (c) => c.close() })
              : chunkedStream(TEXT)()
            : new ReadableStream<Uint8Array>({
                pull() {
                  throw new FizzyError("network", "CALLERTEXT");
                },
              });
        const err = await caught(client(api).uploads.upload({ stream, size }, { filename: "logo.png" }));
        expect(err.code).toBe("usage");
        expect(renderings(err)).not.toContain("CALLERTEXT");
        expect(api.seen).toHaveLength(0);
      });
    }

    it("maps a factory throwing a FizzyError to fixed usage text", async () => {
      const err = await caught(
        client(api).uploads.upload({ stream: () => { throw new FizzyError("network", "CALLERTEXT"); }, size: 12 }, { filename: "logo.png" }),
      );
      expect(err.code).toBe("usage");
      expect(renderings(err)).not.toContain("CALLERTEXT");
    });
  });

  describe("in a browser", () => {
    const browser = (host: Host) => new UploadsService(client(host).raw, undefined, undefined, `${host.origin}/999`, { serverRuntime: false });

    it("refuses a stream factory before any request, pointing to a Blob, File or bytes", async () => {
      let opened = 0;
      const err = await caught(browser(api).upload({ stream: () => { opened++; return chunkedStream(TEXT)(); }, size: 12 }, { filename: "logo.png" }));
      expect(err.code).toBe("usage");
      expect(err.hint).toContain("Blob");
      expect(opened).toBe(0);
      expect(api.seen).toHaveLength(0);
    });

    it("sends bytes without the SDK's User-Agent, which would need the bucket's CORS rules", async () => {
      await browser(api).upload(bytes(), { filename: "logo.png" });
      expect(puts(api)[0]!.headers["user-agent"]).not.toMatch(/fizzy-sdk-ts/);
    });
  });

  describe("probes a stream factory's second opening before the create", () => {
    it("refuses a factory that hands back the same stream", async () => {
      const once = chunkedStream(TEXT)();
      const err = await caught(client(api).uploads.upload({ stream: () => once, size: 12 }, { filename: "logo.png" }));
      expect(err.code).toBe("usage");
      expect(api.seen).toHaveLength(0);
    });

    it("refuses a factory that fails when opened again", async () => {
      let opened = 0;
      const stream = () => {
        if (opened++ > 0) throw new Error("gone");
        return chunkedStream(TEXT)();
      };
      const err = await caught(client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png" }));
      expect(err.code).toBe("usage");
      expect(api.seen).toHaveLength(0);
    });

    it("sends the probed opening as the first PUT, and opens once more per resend", async () => {
      let opened = 0;
      api.puts = [{ status: 503, headers: { "Retry-After": "0" } }];
      await client(api).uploads.upload({ stream: () => { opened++; return chunkedStream(TEXT)(); }, size: 12 }, { filename: "logo.png" });
      expect(opened).toBe(3);
      expect(puts(api).map((p) => p.body.toString())).toEqual([TEXT, TEXT]);
    });

    it("resends when the transport cancels the body mid-read and the attempt answers 503", async () => {
      let opened = 0;
      let stalled!: () => void;
      const reached = new Promise<void>((resolve) => { stalled = resolve; });
      const stream = () => {
        const n = opened++;
        if (n !== 1) return chunkedStream(TEXT)();
        // The first PUT's opening: one chunk, then a read that never settles until cancelled.
        let gave = false;
        return new ReadableStream<Uint8Array>({
          pull(controller) {
            if (gave) {
              stalled();
              return new Promise<void>(() => {});
            }
            gave = true;
            controller.enqueue(new TextEncoder().encode("hello"));
          },
        }, { highWaterMark: 0 });
      };
      const platform = globalThis.fetch;
      let attempts = 0;
      globalThis.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
        if (!(input instanceof Request) || input.method !== "PUT" || attempts++ > 0) return platform(input, init);
        const reader = input.body!.getReader();
        await reader.read();
        const pending = reader.read();
        // The platform's body wrapper pulls from the SDK's stream: wait until that read is pending at the source.
        await reached;
        await reader.cancel(new Error("transport gave up"));
        await pending;
        return new Response(null, { status: 503, headers: { "Retry-After": "0" } });
      };
      try {
        const file = await client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png" });
        expect(file.signedId).toBe("signed-123");
      } finally {
        globalThis.fetch = platform;
      }
      expect(attempts).toBe(2);
      expect(opened).toBe(3);
      expect(puts(api).map((p) => p.body.toString())).toEqual([TEXT]);
    });

    it("cancels the probed opening when the create fails", async () => {
      const cancelled: number[] = [];
      let opened = 0;
      const stream = () => {
        const n = opened++;
        const inner = chunkedStream(TEXT)();
        const reader = inner.getReader();
        return new ReadableStream<Uint8Array>({
          async pull(controller) {
            const { done, value } = await reader.read();
            if (done) controller.close();
            else controller.enqueue(value);
          },
          cancel() {
            cancelled.push(n);
          },
        });
      };
      api.create = () => json({ error: "nope" }, 422);
      const err = await caught(client(api).uploads.upload({ stream, size: 12 }, { filename: "logo.png" }));
      expect(err.code).toBe("validation");
      expect(cancelled).toEqual([1]);
    });
  });

  describe("refuses before any request", () => {
    it.each<[string, () => unknown]>([
      ["a one-shot ReadableStream", () => chunkedStream(TEXT)()],
      ["a one-shot { stream: ReadableStream, size }", () => ({ stream: chunkedStream(TEXT)(), size: 12 })],
      ["a stream without a size", () => ({ stream: chunkedStream(TEXT) })],
      ["a negative size", () => ({ stream: chunkedStream(TEXT), size: -1 })],
      ["a fractional size", () => ({ stream: chunkedStream(TEXT), size: 1.5 })],
      ["a string", () => TEXT],
    ])("%s", async (_label, source) => {
      const err = await caught(client(api).uploads.upload(source() as UploadSource, { filename: "logo.png" }));
      expect(err.code).toBe("usage");
      expect(api.seen).toHaveLength(0);
    });

    it.each<[string, () => UploadSource, string | undefined]>([
      ["bytes", () => bytes(), undefined],
      ["bytes", () => bytes(), ""],
      ["a Blob", () => new Blob([bytes()]), undefined],
      ["a stream", () => ({ stream: chunkedStream(TEXT), size: 12 }), undefined],
    ])("%s without a filename (%s)", async (_label, source, filename) => {
      const err = await caught(client(api).uploads.upload(source(), filename === undefined ? {} : { filename }));
      expect(err.code).toBe("usage");
      expect(api.seen).toHaveLength(0);
    });
  });

  it("takes a File's name and type, and treats an empty contentType as unset", async () => {
    api.create = (o) => json({ ...directUpload(`${o}/x`), filename: "", content_type: undefined, byte_size: undefined });
    const file = await client(api).uploads.upload(new File([bytes()], "photo.jpg", { type: "image/heic" }), { contentType: "" });
    expect(JSON.parse(api.seen[0]!.body.toString()).blob).toMatchObject({ filename: "photo.jpg", content_type: "image/heic" });
    expect({ ...file }).toMatchObject({ filename: "photo.jpg", contentType: "image/heic", byteSize: 12 });
  });

  it("defaults the type by extension, then to application/octet-stream", async () => {
    await client(api).uploads.upload(bytes(), { filename: "notes.constructor" });
    await client(api).uploads.upload(bytes(), { filename: "Report.PDF" });
    const types = api.seen.filter((s) => s.method === "POST").map((s) => JSON.parse(s.body.toString()).blob.content_type);
    expect(types).toEqual(["application/octet-stream", "application/pdf"]);
  });

  describe("progress", () => {
    it("reports bytes and a Blob once, on completion", async () => {
      const seen: [number, number][] = [];
      await client(api).uploads.upload(bytes(), { filename: "logo.png", onProgress: (s, t) => seen.push([s, t]) });
      expect(seen).toEqual([[12, 12]]);
    });

    it("reports a stream as it goes, and starts again from 0 on a resend", async () => {
      api.puts = [{ status: 503, headers: { "Retry-After": "0" } }];
      const seen: number[] = [];
      await client(api).uploads.upload({ stream: chunkedStream(TEXT, 5), size: 12 }, { filename: "logo.png", onProgress: (s) => seen.push(s) });
      expect(seen).toEqual([5, 10, 12, 0, 5, 10, 12]);
    });

    it("never fails the upload for a throwing callback", async () => {
      await client(api).uploads.upload(bytes(), { filename: "logo.png", onProgress: () => { throw new Error("boom"); } });
      expect(puts(api)).toHaveLength(1);
    });
  });

  it("is cancelled by the caller's signal during the PUT", async () => {
    const controller = new AbortController();
    api.puts = [{ status: 503, headers: { "Retry-After": "30" } }];
    const pending = client(api).uploads.upload(bytes(), { filename: "logo.png" }, { signal: controller.signal });
    setTimeout(() => controller.abort(new Error("stop")), 200);
    await expect(pending).rejects.toThrow("stop");
    expect(puts(api)).toHaveLength(1);
  });
});

describe("UploadedFile.richTextTag", () => {
  const file = new UploadedFile("s", `a"b<c>&d'e`, "f", "t", 1);
  it("escapes the sgid, and a caption when given", () => {
    expect(file.richTextTag()).toBe('<action-text-attachment sgid="a&quot;b&lt;c&gt;&amp;d&#39;e"></action-text-attachment>');
    expect(file.richTextTag(`"x" & <y>`)).toBe(
      '<action-text-attachment sgid="a&quot;b&lt;c&gt;&amp;d&#39;e" caption="&quot;x&quot; &amp; &lt;y&gt;"></action-text-attachment>',
    );
  });
});

describe("contentTypeForFilename", () => {
  it("names a type only for the table's own extensions", () => {
    expect(contentTypeForFilename("a.PNG")).toBe("image/png");
    expect(contentTypeForFilename("a.constructor")).toBeUndefined();
    expect(contentTypeForFilename("a.__proto__")).toBeUndefined();
    expect(contentTypeForFilename("noext")).toBeUndefined();
  });

  it("agrees with the MD5 the create sends", async () => {
    expect(await contentMD5(bytes())).toBe(MD5);
  });
});
