/**
 * developmentHttpHosts: named hosts may use plain http, as localhost may, so
 * an app, CLI or MCP server can reach a LAN or self-hosted development Fizzy.
 * The option exempts those exact hosts from HTTPS only, never from the
 * same-origin rule.
 */
import { describe, it, expect, vi, beforeAll, afterAll, afterEach } from "vitest";
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";
import { FizzyError, MagicLinkFlow, createFizzyClient, defaultExecutor } from "../src/index.js";
import { normalizeDevelopmentHttpHosts, permitsCleartext } from "../src/security.js";

const DEV_HOST = "fizzy.10.0.1.1.nip.io";
const STORAGE_HOST = "storage.fizzy.10.0.1.1.nip.io";
const DEV_ORIGIN = `http://${DEV_HOST}:3006`;
const STORAGE_ORIGIN = `http://${STORAGE_HOST}:3006`;
const DEV_BASE = `${DEV_ORIGIN}/999`;
const HTTPS_BASE = "https://fizzy.do/999";

// The hosts don't resolve here: every request must meet a handler.
const server = setupServer();
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

const board = (id: number) => ({
  id: String(id), name: `Board ${id}`, all_access: true,
  created_at: "2026-01-01T00:00:00Z", url: `${DEV_BASE}/boards/${id}`,
});

function usage(build: () => unknown): FizzyError {
  try {
    build();
  } catch (error) {
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
    return error as FizzyError;
  }
  throw new Error("expected a usage error");
}

const client = (baseUrl: string, developmentHttpHosts?: readonly string[]) =>
  createFizzyClient({ accessToken: "tok", baseUrl, enableRetry: false, developmentHttpHosts });

/** Records every request to an origin, answering an empty list. */
function watch(origin: string) {
  const seen: { url: string; authorization: string | null }[] = [];
  server.use(http.all(`${origin}/*`, ({ request }) => {
    seen.push({ url: request.url, authorization: request.headers.get("Authorization") });
    return HttpResponse.json([board(9)]);
  }));
  return seen;
}

describe("developmentHttpHosts: base URL", () => {
  it("lets a listed http base construct, and sends its request there with the credential", async () => {
    const seen: Request[] = [];
    server.use(http.get(`${DEV_BASE}/boards.json`, ({ request }) => {
      seen.push(request);
      return HttpResponse.json([board(1)]);
    }));
    const boards = await client(DEV_BASE, [DEV_HOST]).boards.list();
    expect(boards.map((b) => b.id)).toEqual(["1"]);
    expect(seen).toHaveLength(1);
    expect(new URL(seen[0]!.url).origin).toBe(DEV_ORIGIN);
    expect(seen[0]!.headers.get("Authorization")).toBe("Bearer tok");
  });

  it("still refuses an http base with no hosts listed", () => {
    expect(usage(() => client(DEV_BASE)).message).toMatch(/HTTPS/);
    expect(usage(() => client(DEV_BASE, [])).message).toMatch(/HTTPS/);
  });

  it("does not admit http on an unlisted host", () => {
    expect(usage(() => client("http://evil.example.com/999", [DEV_HOST])).message).toMatch(/HTTPS/);
  });

  it("does not admit a subdomain of a listed host", () => {
    expect(usage(() => client(`${STORAGE_ORIGIN}/999`, [DEV_HOST])).message).toMatch(/HTTPS/);
  });

  it("does not admit a listed host as a suffix of another", () => {
    expect(usage(() => client("http://evil-fizzy.10.0.1.1.nip.io/999", [DEV_HOST])).message).toMatch(/HTTPS/);
    expect(usage(() => client("http://a.test.evil.example/999", ["a.test"])).message).toMatch(/HTTPS/);
  });

  it("matches case-insensitively, either side", () => {
    expect(() => client("http://A.TEST:3006/999", ["a.test"])).not.toThrow();
    expect(() => client("http://a.test:3006/999", ["A.Test"])).not.toThrow();
  });

  it("accepts any port on a listed host", () => {
    for (const port of ["", ":80", ":3006", ":8080"]) {
      expect(() => client(`http://a.test${port}/999`, ["a.test"])).not.toThrow();
    }
  });

  it("accepts an IPv4 literal", () => {
    expect(() => client("http://192.168.1.5:3006/999", ["192.168.1.5"])).not.toThrow();
  });

  it("compares the host the URL parser dials, so userinfo cannot smuggle a listed name", () => {
    expect(usage(() => client("http://listed.test@evil.test/999", ["listed.test"])).message).toMatch(/HTTPS/);
    expect(usage(() => client("http://listed.test:pw@evil.test/999", ["listed.test"])).message).toMatch(/HTTPS/);
  });

  it("refuses a non-http(s) scheme on a listed host", () => {
    expect(usage(() => client("ftp://a.test/999", ["a.test"])).message).toMatch(/HTTPS/);
    expect(usage(() => client("ws://a.test/999", ["a.test"])).message).toMatch(/HTTPS/);
  });

  it("leaves https bases and localhost as they were", () => {
    expect(() => client(HTTPS_BASE, ["a.test"])).not.toThrow();
    expect(() => client("http://localhost:3000/999")).not.toThrow();
    expect(() => client("http://127.0.0.1:3000/999", ["a.test"])).not.toThrow();
  });
});

describe("developmentHttpHosts: entries", () => {
  const malformed: [string, unknown][] = [
    ["a scheme", "http://a.test"],
    ["a port", "a.test:3006"],
    ["a path", "a.test/x"],
    ["a trailing slash", "a.test/"],
    ["a wildcard", "*"],
    ["a wildcard label", "*.a.test"],
    ["empty", ""],
    ["userinfo", "user@a.test"],
    ["a query", "a.test?x"],
    ["a fragment", "a.test#x"],
    ["whitespace", " a.test"],
    ["a backslash", "a.test\\x"],
    ["a bracketed literal", "[::1]"],
    ["a non-string", 42],
  ];
  for (const [what, entry] of malformed) {
    it(`refuses an entry with ${what} at construction, on an https base too`, () => {
      expect(usage(() => client(HTTPS_BASE, [entry as string])).message).toMatch(/developmentHttpHosts|development HTTP host/);
    });
  }

  it("refuses a bare string rather than reading its characters as hosts", () => {
    expect(usage(() => client(HTTPS_BASE, "a.test" as unknown as string[])).message).toMatch(/array/);
  });

  it("normalizes to lowercase, and the predicate matches exactly", () => {
    const hosts = normalizeDevelopmentHttpHosts(["A.Test"]);
    expect([...hosts]).toEqual(["a.test"]);
    expect(permitsCleartext(new URL("http://a.test:1/"), hosts)).toBe(true);
    expect(permitsCleartext(new URL("http://b.a.test/"), hosts)).toBe(false);
    expect(permitsCleartext(new URL("ws://a.test/"), hosts)).toBe(false);
    expect(permitsCleartext(new URL("http://localhost/"))).toBe(true);
  });
});

describe("developmentHttpHosts: never an origin exemption", () => {
  it("follows a same-origin Link on a listed http base", async () => {
    server.use(http.get(`${DEV_BASE}/boards.json`, ({ request }) =>
      new URL(request.url).searchParams.get("page") === "2"
        ? HttpResponse.json([board(2)])
        : HttpResponse.json([board(1)], { headers: { Link: `<${DEV_BASE}/boards.json?page=2>; rel="next"` } })));
    expect((await client(DEV_BASE, [DEV_HOST]).boards.list()).map((b) => b.id)).toEqual(["1", "2"]);
  });

  it("does not follow a pagination Link to another listed host, which gets no request", async () => {
    server.use(http.get(`${DEV_BASE}/boards.json`, () =>
      HttpResponse.json([board(1)], { headers: { Link: `<${STORAGE_ORIGIN}/999/boards.json?page=2>; rel="next"` } })));
    const storage = watch(STORAGE_ORIGIN);
    const boards = await client(DEV_BASE, [DEV_HOST, STORAGE_HOST]).boards.list();
    expect(boards.map((b) => b.id)).toEqual(["1"]);
    expect(storage).toEqual([]);
  });

  it("refuses a page read's Link to another listed host, and its continuation", async () => {
    server.use(http.get(`${DEV_BASE}/boards.json`, () =>
      HttpResponse.json([board(1)], { headers: { Link: `<${STORAGE_ORIGIN}/999/boards.json?page=2>; rel="next"` } })));
    const storage = watch(STORAGE_ORIGIN);
    const c = client(DEV_BASE, [DEV_HOST, STORAGE_HOST]);
    const link = await c.boards.listPage().then(() => undefined, (e: unknown) => e);
    expect(link).toBeInstanceOf(FizzyError);
    expect((link as FizzyError).message).toMatch(/different origin/);
    const continued = await c.boards.listPage({ continuation: `${STORAGE_ORIGIN}/999/boards.json?page=2` })
      .then(() => undefined, (e: unknown) => e);
    expect(continued).toBeInstanceOf(FizzyError);
    expect((continued as FizzyError).code).toBe("usage");
    expect((continued as FizzyError).message).toMatch(/not on the configured origin/);
    expect(storage).toEqual([]);
  });

  it("accepts an absolute http continuation on the listed base origin", async () => {
    const seen = watch(DEV_ORIGIN);
    const page = await client(DEV_BASE, [DEV_HOST]).boards.listPage({ continuation: `${DEV_BASE}/boards.json?page=2` });
    expect(page.items.map((b) => b.id)).toEqual(["9"]);
    expect(seen.map((s) => s.url)).toEqual([`${DEV_BASE}/boards.json?page=2`]);
  });

  it("refuses an absolute URL (a raw per-call baseUrl) on another listed host before sending", async () => {
    const storage = watch(STORAGE_ORIGIN);
    const raw = client(DEV_BASE, [DEV_HOST, STORAGE_HOST]).raw;
    const error = await Promise.resolve()
      .then(() => raw.GET("/boards.json", { baseUrl: `${STORAGE_ORIGIN}/999` }))
      .then((r) => (r as { error?: unknown }).error, (e: unknown) => e);
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
    expect((error as FizzyError).message).toMatch(/off the Fizzy origin/);
    expect(storage).toEqual([]);
  });

  it("refuses a redirect from a listed http base to another listed host", async () => {
    server.use(http.get(`${DEV_BASE}/boards.json`, () =>
      new HttpResponse(null, { status: 302, headers: { Location: `${STORAGE_ORIGIN}/999/boards.json` } })));
    const storage = watch(STORAGE_ORIGIN);
    const error = await client(DEV_BASE, [DEV_HOST, STORAGE_HOST]).boards.list().catch((e: unknown) => e);
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
    expect((error as FizzyError).message).toBe(`Redirect off the Fizzy origin to ${STORAGE_ORIGIN} refused`);
    expect(storage).toEqual([]);
  });

  it("an https base never follows a redirect down to a listed http host", async () => {
    let hops = 0;
    server.use(http.get(`${HTTPS_BASE}/boards.json`, () => {
      hops++;
      return new HttpResponse(null, { status: 302, headers: { Location: `${DEV_BASE}/boards.json` } });
    }));
    const dev = watch(DEV_ORIGIN);
    const error = await client(HTTPS_BASE, [DEV_HOST]).boards.list().catch((e: unknown) => e);
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
    expect((error as FizzyError).message).toBe(`Redirect off the Fizzy origin to ${DEV_ORIGIN} refused`);
    expect(hops).toBe(1);
    expect(dev).toEqual([]);
  });

  it("an https base never follows a Link down to a listed http host", async () => {
    server.use(http.get(`${HTTPS_BASE}/boards.json`, () =>
      HttpResponse.json([board(1)], { headers: { Link: `<${DEV_BASE}/boards.json?page=2>; rel="next"` } })));
    const dev = watch(DEV_ORIGIN);
    const boards = await client(HTTPS_BASE, [DEV_HOST]).boards.list();
    expect(boards.map((b) => b.id)).toEqual(["1"]);
    expect(dev).toEqual([]);
  });
});

describe("developmentHttpHosts: defaultExecutor", () => {
  it("accepts a listed http base and sends on its origin", async () => {
    const urls: string[] = [];
    const sdk = defaultExecutor({
      accessToken: "tok", baseUrl: DEV_BASE, developmentHttpHosts: [DEV_HOST],
      fetch: async (r) => { urls.push(r.url); return HttpResponse.json([board(1)]); },
    });
    const c = createFizzyClient({ baseUrl: DEV_BASE, developmentHttpHosts: [DEV_HOST], executor: sdk });
    expect((await c.boards.list()).map((b) => b.id)).toEqual(["1"]);
    expect(urls).toEqual([`${DEV_BASE}/boards.json`]);
  });

  it("still refuses an http base whose host it was not given, or a malformed entry", () => {
    expect(usage(() => defaultExecutor({ accessToken: "tok", baseUrl: DEV_BASE })).message).toMatch(/HTTPS/);
    expect(usage(() => defaultExecutor({ accessToken: "tok", baseUrl: DEV_BASE, developmentHttpHosts: [`${DEV_HOST}:3006`] })).message)
      .toMatch(/development HTTP host/);
  });

  it("refuses a request moved to another listed host before sending it, as localhost's waiver is localhost's alone", async () => {
    const fetch = vi.fn(async () => HttpResponse.json([]));
    const sdk = defaultExecutor({
      accessToken: "tok", baseUrl: DEV_BASE, developmentHttpHosts: [DEV_HOST, STORAGE_HOST], fetch,
    });
    const c = createFizzyClient({
      baseUrl: DEV_BASE, developmentHttpHosts: [DEV_HOST, STORAGE_HOST],
      executor: (request) => sdk({ ...request, url: request.url.replace(DEV_ORIGIN, STORAGE_ORIGIN) }),
    });
    const error = await c.boards.list().catch((e: unknown) => e);
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
    expect((error as FizzyError).message).toMatch(/different origin/);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("still lets a request moved to localhost through, whatever the base", async () => {
    const fetch = vi.fn(async () => HttpResponse.json([]));
    const sdk = defaultExecutor({ accessToken: "tok", baseUrl: DEV_BASE, developmentHttpHosts: [DEV_HOST], fetch });
    const c = createFizzyClient({
      baseUrl: DEV_BASE, developmentHttpHosts: [DEV_HOST],
      executor: (request) => sdk({ ...request, url: request.url.replace(DEV_ORIGIN, "http://localhost:3006") }),
    });
    await c.boards.list();
    expect(fetch).toHaveBeenCalledTimes(1);
  });
});

describe("developmentHttpHosts: MagicLinkFlow", () => {
  it("signs in to a listed http base", async () => {
    const seen: string[] = [];
    server.use(
      http.post(`${DEV_ORIGIN}/session.json`, ({ request }) => {
        seen.push(request.url);
        return HttpResponse.json({ pending_authentication_token: "pend" }, { status: 201 });
      }),
      http.post(`${DEV_ORIGIN}/session/magic_link.json`, ({ request }) => {
        seen.push(`${request.url} ${request.headers.get("Cookie")}`);
        return HttpResponse.json({ session_token: "st", requires_signup_completion: false });
      }),
    );
    const flow = new MagicLinkFlow({ baseUrl: DEV_ORIGIN, developmentHttpHosts: [DEV_HOST] });
    await flow.createSession("ada@example.com");
    const { sessionToken } = await flow.redeem("123456");
    expect(sessionToken).toBe("st");
    expect(seen).toEqual([
      `${DEV_ORIGIN}/session.json`,
      `${DEV_ORIGIN}/session/magic_link.json pending_authentication_token=pend`,
    ]);
  });

  it("refuses a listed http base without the option, an unlisted host, a subdomain and a malformed entry", async () => {
    const refusal = (build: () => unknown) => {
      try {
        build();
      } catch (e) {
        return e;
      }
      return undefined;
    };
    for (const options of [
      { baseUrl: DEV_ORIGIN },
      { baseUrl: "http://evil.example.com", developmentHttpHosts: [DEV_HOST] },
      { baseUrl: STORAGE_ORIGIN, developmentHttpHosts: [DEV_HOST] },
    ]) {
      // Refused by the constructor, before any step: no flow exists to send anything.
      const error = refusal(() => new MagicLinkFlow(options));
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("usage");
      expect((error as FizzyError).message).toMatch(/HTTPS/);
      expect(refusal(() => MagicLinkFlow.resume("pend", options))).toBeInstanceOf(FizzyError);
    }
    // An https base with a malformed entry still fails construction.
    for (const baseUrl of [DEV_ORIGIN, "https://fizzy.do"]) {
      const malformed = refusal(() => new MagicLinkFlow({ baseUrl, developmentHttpHosts: [`http://${DEV_HOST}`] }));
      expect((malformed as FizzyError).code).toBe("usage");
      expect((malformed as FizzyError).message).toMatch(/development HTTP host/);
    }
  });

  it("keeps its own copy of the options", async () => {
    const urls: string[] = [];
    const sdk = defaultExecutor({
      accessToken: "unused", baseUrl: DEV_ORIGIN, developmentHttpHosts: [DEV_HOST],
      fetch: async (r) => { urls.push(r.url); return HttpResponse.json({ pending_authentication_token: "pend" }, { status: 201 }); },
    });
    const options = { baseUrl: DEV_ORIGIN, developmentHttpHosts: [DEV_HOST], executor: sdk };
    const flow = new MagicLinkFlow(options);
    options.baseUrl = "http://evil.example.com";
    options.developmentHttpHosts.push("evil.example.com");
    await flow.createSession("ada@example.com");
    expect(urls).toEqual([`${DEV_ORIGIN}/session.json`]);
  });

  it("passes the option to the client it builds over an app executor", async () => {
    const urls: string[] = [];
    const sdk = defaultExecutor({
      accessToken: "unused", baseUrl: DEV_ORIGIN, developmentHttpHosts: [DEV_HOST],
      fetch: async (r) => { urls.push(r.url); return HttpResponse.json({ pending_authentication_token: "pend" }, { status: 201 }); },
    });
    const flow = new MagicLinkFlow({ baseUrl: DEV_ORIGIN, developmentHttpHosts: [DEV_HOST], executor: sdk });
    await flow.createSession("ada@example.com");
    expect(urls).toEqual([`${DEV_ORIGIN}/session.json`]);
  });
});

describe("forAccount and the development-host list", () => {
  it("scopes a client from the list validated at construction, not the caller's array", () => {
    const hosts = [DEV_HOST];
    const client = createFizzyClient({ accessToken: "t", baseUrl: DEV_BASE, developmentHttpHosts: hosts });
    hosts.length = 0;
    expect(() => client.forAccount("123")).not.toThrow();
  });
});
