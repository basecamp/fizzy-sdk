/**
 * Fizzy #266 (a redirect off the API origin is refused before anything is
 * sent there) and #269 (a credential Headers refuses is refused without its
 * value, and without a status) hold under the default executor too: the same
 * scenarios as redirect.test.ts and credential-refusal.test.ts, on a client
 * built with `executor: defaultExecutor(...)`. Real listeners on 127.0.0.1.
 */
import { createServer, type IncomingHttpHeaders, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { inspect } from "node:util";
import { afterEach, describe, expect, it } from "vitest";
import { createFizzyClient, defaultExecutor, type DefaultExecutorOptions, type FizzyHooks } from "../src/index.js";
import { cookieAuth } from "../src/auth/cookie-auth.js";
import type { AuthStrategy } from "../src/auth-strategy.js";
import { FizzyError } from "../src/errors.js";
import type { RequestResult } from "../src/hooks.js";

const board = {
  id: "abc123", name: "Board", all_access: true,
  created_at: "2026-01-01T00:00:00Z", url: "https://fizzy.do/999/boards/abc123",
};

const servers: Server[] = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => s.close(r))));
});

async function listen(handler: Parameters<typeof createServer>[1]): Promise<string> {
  const server = createServer(handler);
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

/** A client on the default executor, configured as a client on the default stack would be. */
function onDefaultExecutor(
  baseUrl: string,
  credential: Pick<DefaultExecutorOptions, "accessToken" | "auth">,
  extra: { hooks?: FizzyHooks; enableRetry?: boolean } = {},
) {
  return createFizzyClient({
    baseUrl,
    hooks: extra.hooks,
    executor: defaultExecutor({ ...credential, baseUrl, enableRetry: extra.enableRetry }),
  });
}

const strategies: Record<string, AuthStrategy> = {
  bearer: { authenticate: async (h) => { h.set("Authorization", "Bearer bearer-secret"); } },
  cookie: { authenticate: async (h) => { h.set("Cookie", "session_token=session-secret"); } },
  custom: { authenticate: async (h) => { h.set("X-Api-Key", "custom-secret"); } },
};

describe("redirects under the default executor (#266)", () => {
  for (const [name, auth] of Object.entries(strategies)) {
    it(`refuses a redirect off the origin with nothing sent there (${name})`, async () => {
      const foreign: IncomingHttpHeaders[] = [];
      const foreignOrigin = await listen((req, res) => {
        foreign.push(req.headers);
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify(board));
      });
      let apiRequests = 0;
      const apiOrigin = await listen((_req, res) => {
        apiRequests++;
        res.statusCode = 302;
        res.setHeader("Location", `${foreignOrigin}/collect?sig=1`);
        res.end();
      });

      const client = onDefaultExecutor(`${apiOrigin}/999`, { auth });
      const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);

      expect(foreign, "the foreign origin received a request").toEqual([]);
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("usage");
      expect((error as FizzyError).message).toContain(foreignOrigin);
      expect((error as FizzyError).message).not.toContain("/collect");
      expect(apiRequests).toBe(1);
    });
  }

  it("follows a redirect on the same origin with credentials", async () => {
    const seen: { path: string; cookie?: string }[] = [];
    const apiOrigin = await listen((req, res) => {
      seen.push({ path: req.url!, cookie: req.headers.cookie });
      if (req.url === "/999/boards/abc123") {
        res.statusCode = 302;
        res.setHeader("Location", "/999/boards/moved");
        res.end();
      } else {
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify(board));
      }
    });

    const client = onDefaultExecutor(`${apiOrigin}/999`, { auth: strategies.cookie! });
    expect((await client.boards.get("abc123")).id).toBe("abc123");
    expect(seen).toEqual([
      { path: "/999/boards/abc123", cookie: "session_token=session-secret" },
      { path: "/999/boards/moved", cookie: "session_token=session-secret" },
    ]);
  });

  it("reports the refusal, met on a retry inside the executor, to onRequestEnd", async () => {
    const foreignOrigin = await listen((_req, res) => res.end("{}"));
    let apiRequests = 0;
    const apiOrigin = await listen((_req, res) => {
      apiRequests++;
      if (apiRequests === 1) {
        res.statusCode = 503;
      } else {
        res.statusCode = 302;
        res.setHeader("Location", `${foreignOrigin}/collect`);
      }
      res.end();
    });
    const ends: RequestResult[] = [];
    const client = onDefaultExecutor(`${apiOrigin}/999`, { auth: strategies.custom! }, {
      hooks: { onRequestEnd: (_info, result) => { ends.push(result); } },
    });

    const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);

    expect(apiRequests).toBe(2);
    expect((error as FizzyError).code).toBe("usage");
    expect(ends).toHaveLength(1);
    expect(ends[0]!.error).toBe(error);
  }, 10_000);
});

const SECRET = "SECRETVALUE";

function renderings(value: unknown): string {
  const parts: string[] = [];
  for (let e = value, depth = 0; e && depth < 8; e = (e as { cause?: unknown }).cause, depth++) {
    parts.push(String(e), inspect(e, { depth: Infinity, showHidden: true }));
    if (e instanceof Error) parts.push(e.message, e.stack ?? "");
  }
  return parts.join("\n");
}

describe("a credential Headers refuses, under the default executor (#269)", () => {
  const credentials: Record<string, () => Pick<DefaultExecutorOptions, "accessToken" | "auth">> = {
    bearer: () => ({ accessToken: `x\n${SECRET}` }),
    "bearer NUL": () => ({ accessToken: `x\0${SECRET}` }),
    "bearer above U+00FF": () => ({ accessToken: `x\u0100${SECRET}` }),
    cookie: () => ({ auth: cookieAuth(`session_token=x\r\n${SECRET}`) }),
  };
  for (const [name, credential] of Object.entries(credentials)) {
    it(`is refused without its value and without a status (${name})`, async () => {
      let requests = 0;
      const origin = await listen((_req, res) => { requests++; res.end("{}"); });
      const seen: unknown[] = [];
      const client = onDefaultExecutor(`${origin}/999`, credential(), {
        enableRetry: false,
        hooks: {
          onRequestEnd: (_info, result) => { seen.push(result.error); },
          onOperationEnd: (_info, result) => { seen.push(result.error); },
        },
      });

      const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("auth_required");
      expect((error as FizzyError).httpStatus).toBeUndefined();
      expect(renderings(error)).not.toContain(SECRET);
      expect(seen.length).toBeGreaterThan(0);
      for (const e of seen) expect(renderings(e)).not.toContain(SECRET);
      expect(requests).toBe(0);
    });
  }

  it("is refused without its value on a retry, after one request", async () => {
    let requests = 0;
    const origin = await listen((_req, res) => {
      requests++;
      res.statusCode = 503;
      res.end("{}");
    });
    const tokens = ["good", `x\n${SECRET}`];
    const client = onDefaultExecutor(`${origin}/999`, { accessToken: async () => tokens.shift()! });
    const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);
    expect((error as FizzyError).code).toBe("auth_required");
    expect(renderings(error)).not.toContain(SECRET);
    expect(requests).toBe(1);
  }, 10_000);

  it("passes a provider's own TypeError through", async () => {
    const origin = await listen((_req, res) => res.end("{}"));
    const client = onDefaultExecutor(`${origin}/999`, { accessToken: async () => { throw new TypeError("fetch failed"); } });
    const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);
    expect(error).toBeInstanceOf(TypeError);
    expect((error as Error).message).toBe("fetch failed");
  });
});

describe("a naturally idempotent PATCH under the default executor", () => {
  // UpdateBoard is a PATCH its metadata marks naturally idempotent, with three
  // attempts: the default stack retries it, and so must the default executor.
  async function updateAgainst503Then200(build: (baseUrl: string) => ReturnType<typeof createFizzyClient>) {
    let n = 0;
    const apiOrigin = await listen((req, res) => {
      n++;
      res.setHeader("Content-Type", "application/json");
      if (n === 1) {
        res.statusCode = 503;
        res.end("{}");
      } else {
        res.end(JSON.stringify(board));
      }
    });
    const updated = await build(`${apiOrigin}/999`).boards.update("abc123", { name: "Renamed" });
    return { updated, sends: n };
  }

  it("retries UpdateBoard on 503 then 200 on the ordinary stack", async () => {
    const { updated, sends } = await updateAgainst503Then200((baseUrl) => createFizzyClient({ baseUrl, accessToken: "t" }));
    expect(updated.id).toBe("abc123");
    expect(sends).toBe(2);
  });

  it("retries UpdateBoard on 503 then 200 under the default executor, the request marked idempotent", async () => {
    const marked: boolean[] = [];
    const { updated, sends } = await updateAgainst503Then200((baseUrl) => {
      const sdk = defaultExecutor({ accessToken: "t", baseUrl });
      return createFizzyClient({ baseUrl, executor: (r) => { marked.push(r.idempotent); return sdk(r); } });
    });
    expect(updated.id).toBe("abc123");
    expect(sends).toBe(2);
    expect(marked).toEqual([true]);
  });
});

describe("caller headers over the auth strategy's, under the default executor", () => {
  // SPEC §13 "Order on each request": the strategy authenticates, then the
  // caller's headers replace a same-named one it set, on every attempt and
  // every hop. Real listener: the raw header lines show a doubled value.
  const tenantAuth: AuthStrategy = {
    authenticate: async (h) => {
      h.set("Authorization", "Bearer strategy");
      h.set("X-Tenant", "from-auth");
    },
  };

  async function sendsThrough429AndRedirect() {
    const sends: { path: string; tenant: string[]; authorization: string[] }[] = [];
    const apiOrigin = await listen((req, res) => {
      const tenant: string[] = [];
      const authorization: string[] = [];
      for (let i = 0; i < req.rawHeaders.length; i += 2) {
        const name = req.rawHeaders[i]!.toLowerCase();
        if (name === "x-tenant") tenant.push(req.rawHeaders[i + 1]!);
        if (name === "authorization") authorization.push(req.rawHeaders[i + 1]!);
      }
      sends.push({ path: req.url!, tenant, authorization });
      res.setHeader("Content-Type", "application/json");
      if (sends.length === 1) {
        res.statusCode = 429;
        res.setHeader("Retry-After", "0");
        res.end("{}");
      } else if (sends.length === 2) {
        res.statusCode = 302;
        res.setHeader("Location", "/999/boards/moved");
        res.end();
      } else {
        res.end(JSON.stringify(board));
      }
    });
    return { sends, baseUrl: `${apiOrigin}/999` };
  }

  it("sends the caller's value, once, on the first attempt, the retry and the redirect hop", async () => {
    const { sends, baseUrl } = await sendsThrough429AndRedirect();
    const client = onDefaultExecutor(baseUrl, { auth: tenantAuth });
    await client.boards.get("abc123", { headers: { "X-Tenant": "from-caller" } });
    expect(sends.map((s) => s.path)).toEqual(["/999/boards/abc123", "/999/boards/abc123", "/999/boards/moved"]);
    expect(sends.map((s) => s.tenant)).toEqual([["from-caller"], ["from-caller"], ["from-caller"]]);
    expect(sends.map((s) => s.authorization)).toEqual([["Bearer strategy"], ["Bearer strategy"], ["Bearer strategy"]]);
  });

  it("sends a wrapper's replacement of the request's header, and leaves the credential to the strategy", async () => {
    const { sends, baseUrl } = await sendsThrough429AndRedirect();
    const sdk = defaultExecutor({ auth: tenantAuth, baseUrl });
    const client = createFizzyClient({
      baseUrl,
      executor: (request) => {
        request.headers.set("X-Tenant", "from-wrapper");
        request.headers.set("Authorization", "Bearer wrapper");
        return sdk(request);
      },
    });
    await client.boards.get("abc123", { headers: { "X-Tenant": "from-caller" } });
    expect(sends.map((s) => s.tenant)).toEqual([["from-wrapper"], ["from-wrapper"], ["from-wrapper"]]);
    expect(sends.map((s) => s.authorization)).toEqual([["Bearer strategy"], ["Bearer strategy"], ["Bearer strategy"]]);
  });

  it("sends the strategy's value when the caller set none", async () => {
    const { sends, baseUrl } = await sendsThrough429AndRedirect();
    await onDefaultExecutor(baseUrl, { auth: tenantAuth }).boards.get("abc123");
    expect(sends.map((s) => s.tenant)).toEqual([["from-auth"], ["from-auth"], ["from-auth"]]);
  });
});

describe("a failure to send under the default executor keeps the signed URL out", () => {
  // A transport's failure can quote the request's URL, whose path and query
  // can be signed: the SDK's error carries none of its text, in its message,
  // its cause chain or what the hooks see (as fizzy #268/#269 keep a refused
  // credential out).
  const MARKER = "sig-MARKER-7f3a";
  const signedUrl = `https://fizzy.example.test/999/boards/abc123?signature=${MARKER}`;
  const failures: Array<[string, () => unknown]> = [
    ["a full URL in the message, and in a nested cause", () => new TypeError(`fetch failed: ${signedUrl}`, {
      cause: Object.assign(new Error(`connect ECONNREFUSED /999/boards/abc123?signature=${MARKER}`), { code: "ECONNREFUSED" }),
    })],
    ["a path-only string", () => new Error(`socket hang up on /999/boards/abc123/${MARKER}`)],
    ["an AggregateError's errors", () => new AggregateError([new Error(`attempt to ${signedUrl}`)], "every address failed")],
    ["an own property", () => Object.assign(new Error("request failed"), { request: { url: signedUrl } })],
    ["a thrown string", () => `failed to reach ${signedUrl}`],
  ];

  /** Every string reachable from `value`: own properties, enumerable or not, symbols, prototypes skipped. */
  function reachableText(value: unknown, seen = new Set<unknown>()): string {
    if (typeof value === "string") return value;
    if (value === null || (typeof value !== "object" && typeof value !== "function") || seen.has(value)) return "";
    seen.add(value);
    let text = "";
    for (const key of Reflect.ownKeys(value as object)) {
      const descriptor = Object.getOwnPropertyDescriptor(value, key);
      text += " " + reachableText(descriptor && "value" in descriptor ? descriptor.value : undefined, seen);
    }
    if (value instanceof Error) text += " " + reachableText(value.cause, seen) + " " + value.message + " " + (value.stack ?? "");
    return text;
  }

  for (const [label, failure] of failures) {
    it(`withholds it from the caller and the hooks: ${label}`, async () => {
      const ends: unknown[] = [];
      const client = createFizzyClient({
        baseUrl: "https://fizzy.example.test/999",
        executor: defaultExecutor({
          accessToken: "t", baseUrl: "https://fizzy.example.test/999", enableRetry: false,
          fetch: async () => { throw failure(); },
        }),
        hooks: { onRequestEnd: (_info, result: RequestResult) => { ends.push(result.error); } },
      });
      const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);

      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("network");
      expect((error as FizzyError).retryable).toBe(true);
      expect(ends).toHaveLength(1);
      for (const seen of [error, ends[0]]) {
        expect(inspect(seen, { depth: null, showHidden: true })).not.toContain(MARKER);
        expect(reachableText(seen)).not.toContain(MARKER);
        expect(JSON.stringify(seen)).not.toContain(MARKER);
      }
    });
  }

  it("names the failure's kind, and its code where the transport gave one", async () => {
    const execute = defaultExecutor({
      accessToken: "t", baseUrl: "https://fizzy.example.test/999",
      fetch: async () => { throw failures[0]![1](); },
    });
    const error = await execute({
      operation: { service: "Board", operation: "GetBoard", resourceType: "board", isMutation: false },
      method: "GET", url: "https://fizzy.example.test/999/boards/abc123", headers: new Headers(), body: null,
      idempotent: false, retryPolicy: { maxAttempts: 1, retryOn: [], baseDelayMs: 0, backoff: "constant" },
      requestOptions: {}, signal: undefined,
    }).then(() => null, (e: unknown) => e);
    expect((error as FizzyError).code).toBe("network");
    expect((error as FizzyError).message).toContain("TypeError");
    expect((error as FizzyError).message).toContain("ECONNREFUSED");
    expect(reachableText(error)).not.toContain(MARKER);
  });
});

describe("the request's Accept, User-Agent and Content-Type over the auth strategy's", () => {
  // The default executor puts the executor request's own headers back over
  // what the auth strategy wrote, on every attempt and every hop: only the
  // credentials (Authorization, Cookie) stay the strategy's. A write's 303 is
  // never followed.
  const describingAuth: AuthStrategy = {
    authenticate: async (h) => {
      h.set("Authorization", "Bearer token");
      h.set("Cookie", "session_token=auth");
      h.set("Accept", "application/xml");
      h.set("User-Agent", "strategy/1.0");
      h.set("Content-Type", "text/plain");
    },
  };
  type Send = { method: string; path: string; headers: Record<string, string[]> };
  const NAMES = ["accept", "user-agent", "content-type", "authorization", "cookie"];

  async function recording(answer: (req: { method?: string }, n: number, res: import("node:http").ServerResponse) => void) {
    const sends: Send[] = [];
    const apiOrigin = await listen((req, res) => {
      const headers: Record<string, string[]> = Object.fromEntries(NAMES.map((n) => [n, [] as string[]]));
      for (let i = 0; i < req.rawHeaders.length; i += 2) {
        const name = req.rawHeaders[i]!.toLowerCase();
        if (NAMES.includes(name)) headers[name]!.push(req.rawHeaders[i + 1]!);
      }
      sends.push({ method: req.method!, path: req.url!, headers });
      req.resume();
      req.on("end", () => answer(req, sends.length, res));
    });
    return { sends, baseUrl: `${apiOrigin}/999` };
  }

  const sent = (method: string, path: string, contentType: string[]): Send => ({
    method, path,
    headers: {
      accept: ["application/json"], "user-agent": ["app/1.0"], "content-type": contentType,
      authorization: ["Bearer token"], cookie: ["session_token=auth"],
    },
  });

  const onDefault = (baseUrl: string) => createFizzyClient({
    baseUrl, userAgent: "app/1.0", executor: defaultExecutor({ auth: describingAuth, baseUrl }),
  });

  it("on a GET answered 303 and the hop it follows", async () => {
    const { sends, baseUrl } = await recording((req, _n, res) => {
      if (req.method === "GET" && sends.length === 1) {
        res.statusCode = 303;
        res.setHeader("Location", "/999/boards/moved");
        res.end();
      } else {
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify(board));
      }
    });
    await onDefault(baseUrl).boards.get("abc123");
    expect(sends).toEqual([
      // The SDK's Content-Type (not the strategy's text/plain) on the read and its hop alike.
      sent("GET", "/999/boards/abc123", ["application/json"]),
      sent("GET", "/999/boards/moved", ["application/json"]),
    ]);
  });

  it("on a POST answered 303, sent once and never turned into a GET", async () => {
    const { sends, baseUrl } = await recording((_req, _n, res) => {
      res.statusCode = 303;
      res.setHeader("Location", "/999/boards/abc123");
      res.end();
    });
    const error = await onDefault(baseUrl).boards.create({ name: "New" }).then(() => undefined, (e: unknown) => e);
    expect((error as { code?: string }).code).toBe("api_error");
    expect((error as { httpStatus?: number }).httpStatus).toBe(303);
    expect(sends).toEqual([sent("POST", "/999/boards.json", ["application/json"])]);
  });

  it("on an idempotent PATCH answered 503 and its retry", async () => {
    const { sends, baseUrl } = await recording((_req, n, res) => {
      res.setHeader("Content-Type", "application/json");
      if (n === 1) {
        res.statusCode = 503;
        res.setHeader("Retry-After", "0");
        res.end("{}");
      } else {
        res.end(JSON.stringify(board));
      }
    });
    await onDefault(baseUrl).boards.update("abc123", { name: "Renamed" });
    expect(sends).toEqual([
      sent("PATCH", "/999/boards/abc123", ["application/json"]),
      sent("PATCH", "/999/boards/abc123", ["application/json"]),
    ]);
  });
});
