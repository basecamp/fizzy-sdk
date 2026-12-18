/**
 * The seams a caller opens on the SDK: a fetch passed per call to a raw
 * method, the shipped console logger, how a credential holder renders, and
 * what a refused pagination Link error names.
 */
import { createServer, type IncomingHttpHeaders, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { format, inspect } from "node:util";
import { afterEach, describe, expect, it } from "vitest";
import { createFizzyClient, paginateAll } from "../src/client.js";
import { BearerAuth, bearerAuth, type AuthStrategy } from "../src/auth-strategy.js";
import { CookieAuth, cookieAuth } from "../src/auth/cookie-auth.js";
import { MagicLinkFlow } from "../src/auth/magic-link.js";
import { FizzyError } from "../src/errors.js";
import { consoleHooks } from "../src/hooks.js";
import { otelHooks } from "../src/hooks/otel.js";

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

const custom: AuthStrategy = { authenticate: async (h) => { h.set("X-Api-Key", "custom-secret"); } };

/** A foreign listener recording what reaches it, and an API listener redirecting there. */
async function redirectingPair(status: number) {
  const foreign: IncomingHttpHeaders[] = [];
  const foreignOrigin = await listen((req, res) => {
    foreign.push(req.headers);
    res.setHeader("Content-Type", "application/json");
    res.end(JSON.stringify(board));
  });
  const apiOrigin = await listen((_req, res) => {
    res.statusCode = status;
    res.setHeader("Location", `${foreignOrigin}/collect?sig=signed-marker`);
    res.end();
  });
  return { foreign, foreignOrigin, apiOrigin };
}

type RawResult = { data?: unknown; error?: unknown; response: Response };
type Raw = {
  GET: (path: string, init: unknown) => Promise<RawResult>;
  POST: (path: string, init: unknown) => Promise<RawResult>;
};

describe("a fetch passed per call to a raw method", () => {
  it("follows no redirect off the origin, and sends nothing there (GET)", async () => {
    const { foreign, foreignOrigin, apiOrigin } = await redirectingPair(302);
    const client = createFizzyClient({ auth: custom, baseUrl: `${apiOrigin}/999` });
    const raw = client.raw as unknown as Raw;

    const outcome = await raw
      .GET("/boards/{boardId}", { params: { path: { boardId: "abc123" } }, fetch: (r: Request) => globalThis.fetch(r) })
      .then((result) => result, (e: unknown) => e);

    expect(foreign, "the foreign origin received a request").toEqual([]);
    expect(outcome).toBeInstanceOf(FizzyError);
    expect((outcome as FizzyError).code).toBe("usage");
    expect((outcome as FizzyError).message).toContain(foreignOrigin);
    expect((outcome as FizzyError).message).not.toContain("signed-marker");
  });

  it("follows no redirect answering a write, and sends nothing to its Location (POST 307)", async () => {
    const { foreign, apiOrigin } = await redirectingPair(307);
    const client = createFizzyClient({ auth: custom, baseUrl: `${apiOrigin}/999` });
    const raw = client.raw as unknown as Raw;

    const outcome = await raw
      .POST("/boards.json", { body: { name: "x" }, fetch: (r: Request) => globalThis.fetch(r) })
      .then((result) => result, (e: unknown) => e);

    expect(foreign, "the foreign origin received a request").toEqual([]);
    expect(outcome).toBeInstanceOf(FizzyError);
  });

  it("follows no redirect answering a write, and sends nothing to its Location (POST 302)", async () => {
    // fetch would turn this into a GET to the Location, carrying the strategy's header.
    const { foreign, apiOrigin } = await redirectingPair(302);
    const client = createFizzyClient({ auth: custom, baseUrl: `${apiOrigin}/999` });
    const raw = client.raw as unknown as Raw;

    const outcome = await raw
      .POST("/boards.json", { body: { name: "x" }, fetch: (r: Request) => globalThis.fetch(r) })
      .then((result) => result, (e: unknown) => e);

    expect(foreign, "the foreign origin received a request").toEqual([]);
    expect(outcome).toBeInstanceOf(FizzyError);
  });

  it("refuses an answer from another origin when the fetch follows anyway", async () => {
    // This fetch ignores the request's redirect mode, so the foreign origin is
    // reached before the SDK sees anything: what the SDK can do is refuse to
    // take that origin's answer as the call's.
    const { foreignOrigin, apiOrigin } = await redirectingPair(302);
    const client = createFizzyClient({ auth: custom, baseUrl: `${apiOrigin}/999` });
    const raw = client.raw as unknown as Raw;
    const following = (r: Request) => globalThis.fetch(new Request(r, { redirect: "follow" }));

    const outcome = await raw
      .GET("/boards/{boardId}", { params: { path: { boardId: "abc123" } }, fetch: following })
      .then((result) => result, (e: unknown) => e);

    expect(outcome).toBeInstanceOf(FizzyError);
    expect((outcome as FizzyError).code).toBe("usage");
    expect((outcome as FizzyError).message).toContain(foreignOrigin);
    expect((outcome as FizzyError).message).not.toContain("signed-marker");
  });

  it("is still the transport, and follows a read's redirect on the origin", async () => {
    const paths: string[] = [];
    const apiOrigin = await listen((req, res) => {
      paths.push(req.url!);
      if (req.url === "/999/boards/abc123") {
        res.statusCode = 302;
        res.setHeader("Location", "/999/boards/moved");
        res.end();
      } else {
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify(board));
      }
    });
    const client = createFizzyClient({ auth: custom, baseUrl: `${apiOrigin}/999` });
    const raw = client.raw as unknown as Raw;
    let calls = 0;

    const { data } = await raw.GET("/boards/{boardId}", {
      params: { path: { boardId: "abc123" } },
      fetch: (r: Request) => { calls++; return globalThis.fetch(r); },
    });

    expect(data).toEqual(board);
    expect(paths).toEqual(["/999/boards/abc123", "/999/boards/moved"]);
    expect(calls).toBe(2);
  });
});

describe("consoleHooks", () => {
  const TOKEN = "fcm-TOKEN_abc:123";
  const MARKERS = ["TOKEN_abc", encodeURIComponent(TOKEN), "query-marker", "fragment-marker"];

  function capture() {
    const lines: string[] = [];
    const line = (...a: unknown[]) => { lines.push(a.map(String).join(" ")); };
    return { lines, logger: { log: line, warn: line, error: line } };
  }

  it("prints no path segment that isn't a route literal, nor the query, on any line", () => {
    const { lines, logger } = capture();
    const hooks = consoleHooks({ logRequests: true, logger });
    const url = `https://app.fizzy.do/999/devices/${encodeURIComponent(TOKEN)}?q=query-marker#fragment-marker`;
    const info = { method: "DELETE", url, attempt: 1 };

    hooks.onRequestStart!(info);
    hooks.onRequestEnd!(info, { statusCode: 503, durationMs: 1, fromCache: false });
    hooks.onRequestEnd!(info, { statusCode: 0, durationMs: 1, fromCache: false, error: new Error("fetch failed") });
    hooks.onRetry!(info, 1, new Error("Service unavailable"), 10);

    expect(lines).toHaveLength(4);
    for (const marker of MARKERS) {
      expect(lines.join("\n")).not.toContain(marker);
    }
    expect(lines[0]).toContain("DELETE https://app.fizzy.do/*/devices/*");
    expect(lines[3]).toContain("Retrying DELETE https://app.fizzy.do/*/devices/*");
  });

  it("keeps a .json suffix on a projected segment", () => {
    const { lines, logger } = capture();
    consoleHooks({ logRequests: true, logger }).onRequestStart!({
      method: "GET", url: "https://app.fizzy.do/999/boards/x7.json", attempt: 1,
    });
    expect(lines[0]).toContain("GET https://app.fizzy.do/*/boards/*.json");
  });

  it("prints the method alone for a URL it cannot parse", () => {
    const { lines, logger } = capture();
    consoleHooks({ logRequests: true, logger }).onRequestStart!({ method: "GET", url: "not a url TOKEN_abc", attempt: 1 });
    expect(lines[0]).not.toContain("TOKEN_abc");
  });

  it("prints no device token from an UnregisterDevice call, start, end or error", async () => {
    const api = await listen((_req, res) => { res.statusCode = 503; res.end(); });
    const { lines, logger } = capture();
    const client = createFizzyClient({
      accessToken: "tok", baseUrl: `${api}/999`, enableRetry: false,
      hooks: consoleHooks({ logRequests: true, logger }),
    });

    await client.devices.unregister(TOKEN).catch(() => undefined);

    expect(lines.length).toBeGreaterThanOrEqual(3);
    for (const marker of MARKERS) {
      expect(lines.join("\n")).not.toContain(marker);
    }
  });
});

describe("credential holders render redacted", () => {
  function renderings(value: unknown): string {
    return [
      inspect(value, { depth: null }), inspect(value, { depth: null, showHidden: true }),
      format("%o", value), format("%O", value), format("%s", value), format("%j", value),
      JSON.stringify(value) ?? "", JSON.stringify({ value }) ?? "", String(value), `${value as string}`,
    ].join("\n");
  }

  it("BearerAuth", () => {
    for (const auth of [new BearerAuth("bearer-secret"), bearerAuth("bearer-secret")]) {
      const out = renderings(auth);
      expect(out).not.toContain("bearer-secret");
      expect(out).toContain("[REDACTED]");
    }
  });

  it("CookieAuth", () => {
    for (const auth of [new CookieAuth("session_token=cookie-secret"), cookieAuth("session_token=cookie-secret")]) {
      const out = renderings(auth);
      expect(out).not.toContain("cookie-secret");
      expect(out).toContain("[REDACTED]");
    }
  });

  it("still authenticates with the value it holds", async () => {
    const headers = new Headers();
    await new BearerAuth(async () => "bearer-secret").authenticate(headers);
    await new CookieAuth("session_token=cookie-secret").authenticate(headers);
    expect(headers.get("Authorization")).toBe("Bearer bearer-secret");
    expect(headers.get("Cookie")).toBe("session_token=cookie-secret");
  });

  it("MagicLinkFlow's pending token", () => {
    const flow = MagicLinkFlow.resume("pending-secret", { baseUrl: "https://app.fizzy.do" });
    const out = renderings(flow);
    expect(out).not.toContain("pending-secret");
    expect(out).toContain("[REDACTED]");
    // The accessor callers read is unchanged.
    expect(flow.pendingToken).toBe("pending-secret");
    // Whether one is held is not the secret.
    expect(renderings(new MagicLinkFlow())).not.toContain("[REDACTED]");
  });
});

describe("a refused cross-origin pagination Link", () => {
  it("names its origin only (paginateAll)", async () => {
    const first = new Response(JSON.stringify([board]), {
      headers: {
        "Content-Type": "application/json",
        Link: '<https://evil.example.com/link-path-marker/boards.json?cursor=link-query-marker>; rel="next"',
      },
    });
    const pages = paginateAll(first, (r) => r.json() as Promise<unknown[]>, undefined, "https://app.fizzy.do");
    const error = await (async (): Promise<unknown> => {
      try {
        for await (const _ of pages) { /* drain */ }
      } catch (e) {
        return e;
      }
      return undefined;
    })();
    expect(error).toBeInstanceOf(Error);
    const message = String(error) + (error instanceof Error ? error.message : "") + JSON.stringify(error);
    expect(message).toContain("https://evil.example.com");
    expect(message).not.toContain("link-path-marker");
    expect(message).not.toContain("link-query-marker");
  });
});

describe("a refused cross-origin pagination Link from the services", () => {
  const LINK = '<https://evil.example.com/link-path-marker/boards.json?cursor=link-query-marker>; rel="next"';

  async function linking() {
    const api = await listen((_req, res) => {
      res.setHeader("Content-Type", "application/json");
      res.setHeader("Link", LINK);
      res.end(JSON.stringify([board]));
    });
    return createFizzyClient({ accessToken: "tok", baseUrl: `${api}/999`, enableRetry: false });
  }

  function expectOriginOnly(error: unknown) {
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("api_error");
    const out = [String(error), (error as Error).message, (error as Error).stack ?? "", JSON.stringify(error), inspect(error)].join("\n");
    expect(out).toContain("https://evil.example.com");
    expect(out).not.toContain("link-path-marker");
    expect(out).not.toContain("link-query-marker");
  }

  it("names its origin only from a page read", async () => {
    const client = await linking();
    expectOriginOnly(await client.boards.listPage().then(() => undefined, (e: unknown) => e));
  });
});

describe("more of the per-call fetch seam", () => {
  it("covers raw.request, whose init is its third argument", async () => {
    const { foreign, foreignOrigin, apiOrigin } = await redirectingPair(302);
    const client = createFizzyClient({ auth: custom, baseUrl: `${apiOrigin}/999` });
    const raw = client.raw as unknown as { request: (m: string, p: string, i: unknown) => Promise<RawResult> };

    const outcome = await raw
      .request("get", "/boards/{boardId}", { params: { path: { boardId: "abc123" } }, fetch: (r: Request) => globalThis.fetch(r) })
      .then((result) => result, (e: unknown) => e);

    expect(foreign).toEqual([]);
    expect(outcome).toBeInstanceOf(FizzyError);
    expect((outcome as FizzyError).message).toContain(foreignOrigin);
  });

  it("covers a client built on an executor", async () => {
    const { foreign, apiOrigin } = await redirectingPair(302);
    const client = createFizzyClient({
      baseUrl: `${apiOrigin}/999`,
      executor: async () => { throw new Error("the per-call fetch replaces the executor here"); },
    });
    const raw = client.raw as unknown as Raw;

    const outcome = await raw
      .GET("/boards/{boardId}", {
        params: { path: { boardId: "abc123" } },
        headers: { "X-Api-Key": "custom-secret" },
        fetch: (r: Request) => globalThis.fetch(r),
      })
      .then((result) => result, (e: unknown) => e);

    expect(foreign).toEqual([]);
    expect(outcome).toBeInstanceOf(FizzyError);
    expect((outcome as FizzyError).code).toBe("usage");
  });
});

describe("otelHooks", () => {
  it("records a request span's http.url as origin and route literals only", () => {
    const attributes: Record<string, unknown>[] = [];
    const span = { setAttribute() {}, setStatus() {}, recordException() {}, end() {} };
    const hooks = otelHooks({
      recordRequestSpans: true,
      tracer: {
        startSpan: (_name: string, options?: { attributes?: Record<string, unknown> }) => {
          attributes.push(options?.attributes ?? {});
          return span;
        },
      } as never,
    });
    const url = `https://app.fizzy.do/999/devices/${encodeURIComponent("fcm-TOKEN_abc:123")}?q=query-marker`;

    hooks.onRequestStart!({ method: "DELETE", url, attempt: 1 });
    hooks.onRequestEnd!({ method: "DELETE", url, attempt: 1 }, { statusCode: 204, durationMs: 1, fromCache: false });

    expect(attributes[0]!["http.url"]).toBe("https://app.fizzy.do/*/devices/*");
  });
});

describe("magic-link results render their token redacted", () => {
  it("under util.inspect, keeping the fields callers read", async () => {
    const api = await listen((req, res) => {
      res.setHeader("Content-Type", "application/json");
      if (req.url === "/session.json") {
        res.statusCode = 201;
        res.end(JSON.stringify({ pending_authentication_token: "pending-secret" }));
      } else {
        res.end(JSON.stringify({ session_token: "session-secret", requires_signup_completion: false }));
      }
    });
    const flow = new MagicLinkFlow({ baseUrl: api });

    const requested = await flow.createSession("someone@example.com");
    const redeemed = await flow.redeem("123456");

    expect(inspect(requested)).not.toContain("pending-secret");
    expect(inspect(redeemed, { depth: null })).not.toContain("session-secret");
    expect(format("%o", redeemed)).not.toContain("session-secret");
    expect(inspect(redeemed)).toContain("[REDACTED]");
    expect(requested.pendingAuthenticationToken).toBe("pending-secret");
    expect(redeemed.sessionToken).toBe("session-secret");
    expect({ ...redeemed }.sessionToken).toBe("session-secret");
  });
});
