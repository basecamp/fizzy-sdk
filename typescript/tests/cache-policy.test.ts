/**
 * The SDK-owned cache policy (basecamp-sdk SPEC §13 "Cache Policy and Reactive
 * Reads", §17 "ETag Caching"), ported from basecamp-sdk's tests of the same
 * behaviour (typescript/tests/request-options.test.ts, executor.test.ts,
 * etag-store-final-url.test.ts, page-sibling-request-options.test.ts) onto
 * fizzy's boards: the key and its values, the directive with no store, the
 * policy under an app executor, and the ETag store's answers, keying,
 * stepping aside and eviction.
 */
import { describe, it, expect } from "vitest";
import {
  CACHE_POLICY,
  CookieAuth,
  createFizzyClient,
  defaultExecutor,
  FizzyError,
  requestOptionsFor,
  type CachePolicy,
  type DefaultExecutorOptions,
  type ExecutorRequest,
  type FizzyClientOptions,
  type RequestOptions,
} from "../src/index.js";

const ORIGIN = "https://fizzy.example.test";
const BASE = `${ORIGIN}/999`;

const board = (id: number) => ({
  id: String(id),
  name: `Board ${id}`,
  all_access: true,
  created_at: "2026-01-01T00:00:00Z",
  url: `${BASE}/boards/${id}`,
});

const json = (body: unknown, init: ResponseInit = {}): Response =>
  new Response(JSON.stringify(body), {
    status: 200,
    ...init,
    headers: { "Content-Type": "application/json", ...(init.headers as Record<string, string> | undefined) },
  });

interface Seen {
  url: string;
  method: string;
  headers: Record<string, string>;
  options: RequestOptions | undefined;
}

/** A transport that answers `responses` in order and records what it was handed. */
function scripted(responses: Array<Response | (() => Response)>) {
  const seen: Seen[] = [];
  let i = 0;
  const fetch = async (request: Request): Promise<Response> => {
    seen.push({
      url: request.url,
      method: request.method,
      headers: Object.fromEntries(request.headers),
      options: requestOptionsFor(request),
    });
    const next = responses[i++];
    if (!next) throw new Error(`unexpected send: ${request.method} ${request.url}`);
    const response = typeof next === "function" ? next() : next;
    if (!response.url) Object.defineProperty(response, "url", { value: request.url });
    return response;
  };
  return { seen, fetch };
}

const client = (fetch: (r: Request) => Promise<Response>, extra: Partial<FizzyClientOptions> = {}) =>
  createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch, enableRetry: false, ...extra });

const failure = (promise: Promise<unknown>): Promise<unknown> => promise.then(
  () => { throw new Error("expected the call to fail"); },
  (error: unknown) => error,
);

const cacheOnly: RequestOptions = { values: { [CACHE_POLICY]: "cache-only" } };
const networkOnly: RequestOptions = { values: { [CACHE_POLICY]: "network-only" } };

describe("the CACHE_POLICY key", () => {
  it("is a registered symbol, exported with its value type", () => {
    expect(typeof CACHE_POLICY).toBe("symbol");
    expect(Symbol.keyFor(CACHE_POLICY)).toBe("@37signals/fizzy.cachePolicy");
    const values: CachePolicy[] = ["default", "cache-only", "network-only"];
    expect(values).toHaveLength(3);
  });
});

describe("no SDK store: the policy in HTTP's terms", () => {
  it("cache-only sets Cache-Control: only-if-cached, and the transport sees the key", async () => {
    const t = scripted([json(board(1))]);
    await client(t.fetch).boards.get(1, cacheOnly);
    expect(t.seen[0]!.headers["cache-control"]).toBe("only-if-cached");
    expect(t.seen[0]!.options?.values?.[CACHE_POLICY]).toBe("cache-only");
  });

  it("network-only sets Cache-Control: no-cache, on every page of a walk", async () => {
    const t = scripted([
      json([board(1)], { headers: { Link: `<${BASE}/boards.json?page=2>; rel="next"` } }),
      json([board(2)]),
    ]);
    const boards = await client(t.fetch).boards.list(undefined, networkOnly);
    expect(boards.map((b) => b.id)).toEqual(["1", "2"]);
    expect(t.seen.map((s) => s.headers["cache-control"])).toEqual(["no-cache", "no-cache"]);
    expect(t.seen.map((s) => s.options?.values?.[CACHE_POLICY])).toEqual(["network-only", "network-only"]);
  });

  it("network-only sets no-cache on every retry attempt", async () => {
    const t = scripted([json({ error: "busy" }, { status: 503, headers: { "Retry-After": "0" } }), json(board(1))]);
    await client(t.fetch, { enableRetry: true }).boards.get(1, networkOnly);
    expect(t.seen.map((s) => s.headers["cache-control"])).toEqual(["no-cache", "no-cache"]);
  });

  it("a page read carries the call's policy", async () => {
    const t = scripted([json([board(1)], { headers: { Link: `<${BASE}/boards.json?page=2>; rel="next"` } }), json([board(2)])]);
    const c = client(t.fetch);
    const first = await c.boards.listPage(undefined, cacheOnly);
    await c.boards.listPage({ continuation: first.next! }, networkOnly);
    expect(t.seen.map((s) => s.headers["cache-control"])).toEqual(["only-if-cached", "no-cache"]);
  });

  it("a caller Cache-Control header replaces the directive", async () => {
    const t = scripted([json(board(1))]);
    await client(t.fetch).boards.get(1, { ...cacheOnly, headers: { "Cache-Control": "max-age=60" } });
    expect(t.seen[0]!.headers["cache-control"]).toBe("max-age=60");
  });

  it("default, and a value that is not a policy, set no Cache-Control", async () => {
    const t = scripted([json(board(1)), json(board(1))]);
    const c = client(t.fetch);
    await c.boards.get(1, { values: { [CACHE_POLICY]: "default" } });
    await c.boards.get(1, { values: { [CACHE_POLICY]: "cache-first" } });
    expect(t.seen.map((s) => s.headers["cache-control"])).toEqual([undefined, undefined]);
  });

  it("a write under cache-only is sent once, with no Cache-Control", async () => {
    const t = scripted([json(board(1), { status: 201 })]);
    await client(t.fetch).boards.create({ name: "x" }, cacheOnly);
    expect(t.seen).toHaveLength(1);
    expect(t.seen[0]!.method).toBe("POST");
    expect(t.seen[0]!.headers["cache-control"]).toBeUndefined();
  });

  it("a 504 to cache-only is cache_miss, not retryable and not retried", async () => {
    const t = scripted([new Response(null, { status: 504 }), json(board(1))]);
    const error = await failure(client(t.fetch, { enableRetry: true }).boards.get(1, cacheOnly));
    expect((error as FizzyError).code).toBe("cache_miss");
    expect((error as FizzyError).retryable).toBe(false);
    expect(t.seen).toHaveLength(1);
  });
});

describe("under an app executor", () => {
  function recorder(responses: Response[]) {
    const seen: ExecutorRequest[] = [];
    const executor = async (request: ExecutorRequest): Promise<Response> => {
      seen.push(request);
      const next = responses.shift();
      if (!next) throw new Error("unexpected execute");
      return next;
    };
    return { seen, executor };
  }
  const onExecutor = (executor: (r: ExecutorRequest) => Promise<Response>) =>
    createFizzyClient({ baseUrl: BASE, executor, enableRetry: false });

  it("a read's policy reaches execute, with the matching Cache-Control", async () => {
    const t = recorder([json(board(1)), json(board(1))]);
    const c = onExecutor(t.executor);
    await c.boards.get(1, cacheOnly);
    await c.boards.get(1, networkOnly);
    expect(t.seen.map((r) => [r.requestOptions.values?.[CACHE_POLICY], r.headers.get("Cache-Control")])).toEqual([
      ["cache-only", "only-if-cached"],
      ["network-only", "no-cache"],
    ]);
  });

  it("a mutation's policy reaches execute as default, with no Cache-Control; other values are kept", async () => {
    const mine = Symbol("mine");
    const t = recorder([json(board(2), { status: 201 }), json(board(3), { status: 201 })]);
    const c = onExecutor(t.executor);
    await c.boards.create({ name: "x" }, { values: { [CACHE_POLICY]: "cache-only", [mine]: "kept" } });
    await c.boards.create({ name: "y" }, { values: { [CACHE_POLICY]: "bogus" } });
    expect(t.seen.map((r) => r.requestOptions.values?.[CACHE_POLICY])).toEqual(["default", "default"]);
    expect(t.seen[0]!.requestOptions.values?.[mine]).toBe("kept");
    expect(Object.isFrozen(t.seen[0]!.requestOptions)).toBe(true);
    expect(t.seen.map((r) => r.headers.get("Cache-Control"))).toEqual([null, null]);
  });

  it("a 504 to cache-only is cache_miss, executed once", async () => {
    const t = recorder([new Response(null, { status: 504 })]);
    const error = await failure(onExecutor(t.executor).boards.get(1, cacheOnly));
    expect((error as FizzyError).code).toBe("cache_miss");
    expect(t.seen).toHaveLength(1);
  });

  it("each page of a walk and each page read carries the policy", async () => {
    const t = recorder([
      json([board(1)], { headers: { Link: `<${BASE}/boards.json?page=2>; rel="next"` } }),
      json([board(2)]),
      json([board(1)]),
    ]);
    const c = onExecutor(t.executor);
    await c.boards.list(undefined, networkOnly);
    await c.boards.listPage(undefined, cacheOnly);
    expect(t.seen.map((r) => [r.requestOptions.values?.[CACHE_POLICY], r.headers.get("Cache-Control")])).toEqual([
      ["network-only", "no-cache"],
      ["network-only", "no-cache"],
      ["cache-only", "only-if-cached"],
    ]);
  });
});

describe("with the SDK's ETag store", () => {
  it("default revalidates: the stored validator is sent, and a 304 is answered from the store", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), new Response(null, { status: 304, headers: { ETag: '"a"' } })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    expect((await c.boards.get(1)).name).toBe("Board 1");
    expect(t.seen[1]!.headers["if-none-match"]).toBe('"a"');
    expect(t.seen[1]!.headers["cache-control"]).toBeUndefined();
  });

  it("a warm cache-only read is answered from the store with no send", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    expect((await c.boards.get(1, cacheOnly)).id).toBe("1");
    expect(t.seen).toHaveLength(1);
  });

  it("a cold cache-only read is cache_miss with no send, not retryable, not retried", async () => {
    const t = scripted([]);
    const c = client(t.fetch, { enableCache: true, enableRetry: true });
    const error = await failure(c.boards.get(1, cacheOnly));
    expect((error as FizzyError).code).toBe("cache_miss");
    expect((error as FizzyError).retryable).toBe(false);
    expect(t.seen).toHaveLength(0);
  });

  it("a cache-only read the store would answer still honours an already-aborted signal", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    const controller = new AbortController();
    controller.abort();
    await failure(c.boards.get(1, { ...cacheOnly, signal: controller.signal }));
    expect(t.seen).toHaveLength(1);
  });

  it("the request hooks see a store-answered read as from cache", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } })]);
    const ends: Array<[number, boolean]> = [];
    const c = client(t.fetch, { enableCache: true, hooks: { onRequestEnd: (_i, r) => ends.push([r.statusCode, r.fromCache]) } });
    await c.boards.get(1);
    await c.boards.get(1, cacheOnly);
    await failure(c.boards.get(2, cacheOnly));
    expect(ends).toEqual([[200, false], [200, true], [504, false]]);
  });

  it("network-only goes to the origin with the validator and no-cache; a 304 confirms the entry; a 200 is stored", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
      json({ ...board(1), name: "Renamed" }, { headers: { ETag: '"b"' } }),
    ]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    expect((await c.boards.get(1, networkOnly)).name).toBe("Board 1");
    expect(t.seen[1]!.headers["if-none-match"]).toBe('"a"');
    expect(t.seen[1]!.headers["cache-control"]).toBe("no-cache");
    expect((await c.boards.get(1, networkOnly)).name).toBe("Renamed");
    expect((await c.boards.get(1, cacheOnly)).name).toBe("Renamed");
    expect(t.seen).toHaveLength(3);
  });

  it("a write under cache-only is sent", async () => {
    const t = scripted([json(board(1), { status: 201 })]);
    await client(t.fetch, { enableCache: true }).boards.create({ name: "x" }, cacheOnly);
    expect(t.seen).toHaveLength(1);
  });

  for (const status of [401, 403, 404, 410]) {
    it(`evicts the entry on ${status}`, async () => {
      const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), json({ error: "gone" }, { status })]);
      const c = client(t.fetch, { enableCache: true });
      await c.boards.get(1);
      await c.boards.get(1).catch(() => undefined);
      expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
    });
  }

  it("keeps the entry on 503", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), json({ error: "busy" }, { status: 503 })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await c.boards.get(1).catch(() => undefined);
    expect((await c.boards.get(1, cacheOnly)).id).toBe("1");
  });
});

describe("the ETag store's key covers every credential", () => {
  const asIdentity = (header: string, value: () => string) =>
    ({ authenticate: async (headers: Headers) => { headers.set(header, value()); } });

  for (const header of ["Authorization", "Cookie", "X-Session"]) {
    it(`keys entries on the ${header} credential the strategy set, so identities never share them`, async () => {
      let who = "alice";
      const t = scripted([json(board(1), { headers: { ETag: '"alice"' } }), json(board(2), { headers: { ETag: '"bob"' } })]);
      const c = createFizzyClient({ baseUrl: BASE, fetch: t.fetch, enableCache: true, auth: asIdentity(header, () => `session=${who}`) });
      await c.boards.get(1);
      who = "bob";
      expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
      await c.boards.get(1);
      expect(t.seen[1]!.headers["if-none-match"]).toBeUndefined();
      who = "alice";
      expect((await c.boards.get(1, cacheOnly)).id).toBe("1");
      expect(t.seen).toHaveLength(2);
    });
  }

  it("keys on the credential's name too: a bearer and a cookie carrying the same value never share an entry", async () => {
    let name = "Authorization";
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } })]);
    const c = createFizzyClient({
      baseUrl: BASE, fetch: t.fetch, enableCache: true,
      auth: { authenticate: async (headers: Headers) => { headers.set(name, "same"); } },
    });
    await c.boards.get(1);
    expect((await c.boards.get(1, cacheOnly)).id).toBe("1");
    name = "Cookie";
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
    expect(t.seen).toHaveLength(1);
  });

  it("CookieAuth's session is part of the key", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } })]);
    const alice = createFizzyClient({ baseUrl: BASE, fetch: t.fetch, enableCache: true, auth: new CookieAuth("session_token=alice") });
    await alice.boards.get(1);
    expect((await alice.boards.get(1, cacheOnly)).id).toBe("1");
    expect(t.seen[0]!.headers["cookie"]).toBe("session_token=alice");
  });
});

describe("the ETag store steps aside for a customized call", () => {
  it("a call with any caller header gets no validator, and its answer is not stored", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json(board(1), { headers: { ETag: '"z"' } }),
      new Response(null, { status: 304 }),
    ]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await c.boards.get(1, { headers: { "X-Tenant": "t1" } });
    expect(t.seen[1]!.headers["if-none-match"]).toBeUndefined();
    await c.boards.get(1);
    expect(t.seen[2]!.headers["if-none-match"]).toBe('"a"');
  });

  for (const [name, options] of [
    ["a caller header", { headers: { "X-Tenant": "t1" } }],
    ["configure", { configure: () => {} }],
    ["a caller conditional header", { headers: { "If-None-Match": '"a"' } }],
  ] as Array<[string, RequestOptions]>) {
    it(`a cache-only call carrying ${name} is cache_miss with no send, warm store or not`, async () => {
      const t = scripted([json(board(1), { headers: { ETag: '"a"' } })]);
      const c = client(t.fetch, { enableCache: true });
      await c.boards.get(1);
      expect((await failure(c.boards.get(1, { ...options, ...cacheOnly })) as FizzyError).code).toBe("cache_miss");
      expect(t.seen).toHaveLength(1);
    });

    it(`a cache-only walk carrying ${name} is cache_miss with no send`, async () => {
      const t = scripted([json([board(1)], { headers: { ETag: '"p1"' } })]);
      const c = client(t.fetch, { enableCache: true });
      await c.boards.list();
      expect((await failure(c.boards.list(undefined, { ...options, ...cacheOnly })) as FizzyError).code).toBe("cache_miss");
      expect(t.seen).toHaveLength(1);
    });
  }
});

describe("walks and page reads through the ETag store", () => {
  const link = `<${BASE}/boards.json?page=2>; rel="next"`;

  it("a cache-only walk is answered page by page from the store", async () => {
    const t = scripted([
      json([board(1)], { headers: { ETag: '"p1"', Link: link } }),
      json([board(2)], { headers: { ETag: '"p2"' } }),
    ]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.list();
    expect((await c.boards.list(undefined, cacheOnly)).map((b) => b.id)).toEqual(["1", "2"]);
    expect(t.seen).toHaveLength(2);
  });

  it("a cache-only walk whose follow-up page is not stored is cache_miss, with no send", async () => {
    const t = scripted([json([board(1)], { headers: { ETag: '"p1"', Link: link } }), json([board(2)])]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.list();
    expect((await failure(c.boards.list(undefined, cacheOnly)) as FizzyError).code).toBe("cache_miss");
    expect(t.seen).toHaveLength(2);
  });

  it("a revalidated walk keeps walking: a 304 on page 1 serves the stored Link, and page 2 revalidates too", async () => {
    const t = scripted([
      json([board(1)], { headers: { ETag: '"p1"', Link: link } }),
      json([board(2)], { headers: { ETag: '"p2"' } }),
      new Response(null, { status: 304, headers: { ETag: '"p1"' } }),
      new Response(null, { status: 304, headers: { ETag: '"p2"' } }),
    ]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.list();
    expect((await c.boards.list()).map((b) => b.id)).toEqual(["1", "2"]);
    expect(t.seen[3]!.url).toBe(`${BASE}/boards.json?page=2`);
    expect(t.seen[3]!.headers["if-none-match"]).toBe('"p2"');
  });

  it("a cache-only page read is answered from the store, Link and X-Total-Count included", async () => {
    const t = scripted([
      json([board(1)], { headers: { ETag: '"p1"', Link: link, "X-Total-Count": "2" } }),
      json([board(2)], { headers: { ETag: '"p2"', "X-Total-Count": "2" } }),
    ]);
    const c = client(t.fetch, { enableCache: true });
    const first = await c.boards.listPage();
    await c.boards.listPage({ continuation: first.next! });
    const cached = await c.boards.listPage(undefined, cacheOnly);
    expect(cached.next).toBe(`${BASE}/boards.json?page=2`);
    expect(cached.totalCount).toBe(2);
    const second = await c.boards.listPage({ continuation: cached.next! }, cacheOnly);
    expect(second.items.map((b) => b.id)).toEqual(["2"]);
    expect(t.seen).toHaveLength(2);
  });

  it("a cold cache-only page read is cache_miss, unsent", async () => {
    const t = scripted([]);
    const error = await failure(client(t.fetch, { enableCache: true }).boards.listPage(undefined, cacheOnly));
    expect((error as FizzyError).code).toBe("cache_miss");
    expect(t.seen).toHaveLength(0);
  });

  it("a page a custom fetch answered from another URL is not stored, so a cache-only walk misses", async () => {
    const seen: string[] = [];
    const fetch = async (request: Request): Promise<Response> => {
      seen.push(request.url);
      const page2 = request.url.endsWith("/v2/page2.json");
      const response = page2
        ? json([board(2)], { headers: { ETag: '"p2"' } })
        : json([board(1)], { headers: { ETag: '"p1"', Link: '<page2.json>; rel="next"' } });
      // The custom fetch followed a redirect itself: page 1 ends at /v2.
      Object.defineProperty(response, "url", { value: page2 ? request.url : `${BASE}/v2/boards.json` });
      return response;
    };
    const c = client(fetch, { enableCache: true });
    // The network walk still resolves the relative link against the final URL.
    expect((await c.boards.list()).map((b) => b.id)).toEqual(["1", "2"]);
    expect(seen[1]).toBe(`${BASE}/v2/page2.json`);
    expect((await failure(c.boards.list(undefined, cacheOnly)) as FizzyError).code).toBe("cache_miss");
    expect(seen).toHaveLength(2);
  });

  it("a custom fetch's redirected 200 is not stored under the source key, and evicts its entry", async () => {
    let n = 0;
    const c = client(async (request) => {
      const response = n++ === 0
        ? json(board(1), { headers: { ETag: '"a"' } })
        : json(board(2), { headers: { ETag: '"b"' } });
      Object.defineProperty(response, "url", { value: n === 1 ? request.url : `${BASE}/boards/2` });
      return response;
    }, { enableCache: true });
    await c.boards.get(1);
    expect((await c.boards.get(1)).name).toBe("Board 2");
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
  });

  it("a custom fetch's redirected 304 does not replay the source body", async () => {
    const sent: Array<string | null> = [];
    let n = 0;
    const c = client(async (request) => {
      sent.push(request.headers.get("If-None-Match"));
      if (n++ === 0) return json(board(1), { headers: { ETag: '"a"' } });
      const response = new Response(null, { status: 304, headers: { ETag: '"a"' } });
      Object.defineProperty(response, "url", { value: `${BASE}/boards/2` });
      return response;
    }, { enableCache: true });
    await c.boards.get(1);
    const error = await failure(c.boards.get(1));
    expect(error).toBeInstanceOf(Error);
    expect(sent).toEqual([null, '"a"']);
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
  });
});

describe("review round 1: identity, middleware, redirects and step-aside", () => {
  const byWho = (state: { who: string }) =>
    ({ authenticate: async (headers: Headers) => { headers.set("Authorization", `Bearer ${state.who}`); } });
  const tooMany = () => json({ error: "slow down" }, { status: 429, headers: { "Retry-After": "0" } });

  it("a retry that re-authenticates as another identity is keyed and validated as that identity", async () => {
    const state = { who: "A" };
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      () => { state.who = "B"; return tooMany(); },
      json(board(2), { headers: { ETag: '"b"' } }),
    ]);
    const c = createFizzyClient({ baseUrl: BASE, fetch: t.fetch, enableCache: true, auth: byWho(state) });
    state.who = "A";
    await c.boards.get(1);
    expect((await c.boards.get(1)).name).toBe("Board 2");
    // The retry went out as B, with no validator (B had nothing stored).
    expect(t.seen[2]!.headers["authorization"]).toBe("Bearer B");
    expect(t.seen[2]!.headers["if-none-match"]).toBeUndefined();
    expect((await c.boards.get(1, cacheOnly)).name).toBe("Board 2");
    state.who = "A";
    expect((await c.boards.get(1, cacheOnly)).name).toBe("Board 1");
  });

  it("a retry's 304 is answered from the retrying identity's entry, never the first attempt's", async () => {
    const state = { who: "B" };
    const t = scripted([
      json(board(2), { headers: { ETag: '"b"' } }),
      json(board(1), { headers: { ETag: '"a"' } }),
      () => { state.who = "B"; return tooMany(); },
      new Response(null, { status: 304, headers: { ETag: '"b"' } }),
    ]);
    const c = createFizzyClient({ baseUrl: BASE, fetch: t.fetch, enableCache: true, auth: byWho(state) });
    await c.boards.get(1);
    state.who = "A";
    await c.boards.get(1);
    expect((await c.boards.get(1)).name).toBe("Board 2");
    expect(t.seen[2]!.headers["if-none-match"]).toBe('"a"');
    expect(t.seen[3]!.headers["if-none-match"]).toBe('"b"');
  });

  for (const how of ["in place", "on a replacement Request"]) {
    it(`keys on the credential a client middleware set ${how}`, async () => {
      const state = { who: "A" };
      const t = scripted([json(board(1), { headers: { ETag: '"a"' } })]);
      const c = client(t.fetch, { enableCache: true });
      c.use({
        onRequest({ request }) {
          if (how === "in place") {
            request.headers.set("Authorization", `Bearer ${state.who}`);
            return undefined;
          }
          const headers = new Headers(request.headers);
          headers.set("Authorization", `Bearer ${state.who}`);
          return new Request(request, { headers });
        },
      });
      await c.boards.get(1);
      expect((await c.boards.get(1, cacheOnly)).id).toBe("1");
      state.who = "B";
      expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
      expect(t.seen).toHaveLength(1);
    });
  }

  it("a redirect gets no validator, and its target neither replays nor replaces the source's entry", async () => {
    const moved = () => new Response(null, { status: 301, headers: { Location: `${BASE}/boards/2.json` } });
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      moved,
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
      moved,
      json(board(2), { headers: { ETag: '"t"' } }),
    ]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    // The target's 304 is not the store's to answer: it surfaces as the 304 it is.
    const error = await failure(c.boards.get(1));
    expect(error).toBeInstanceOf(FizzyError);
    expect(t.seen[1]!.headers["if-none-match"]).toBe('"a"');
    expect(t.seen[2]!.url).toBe(`${BASE}/boards/2.json`);
    expect(t.seen[2]!.headers["if-none-match"]).toBeUndefined();
    // The source redirected, so its entry is gone; the target's 200 reaches
    // the caller and is not stored under the source's key.
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
    expect((await c.boards.get(1)).name).toBe("Board 2");
    expect(t.seen[4]!.headers["if-none-match"]).toBeUndefined();
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
  });

  it("a redirected page read is neither stored nor answered from the store", async () => {
    const link = `<${BASE}/boards.json?page=2>; rel="next"`;
    const t = scripted([
      json([board(1)], { headers: { ETag: '"p1"', Link: link } }),
      json([board(2)], { headers: { ETag: '"p2"' } }),
      () => new Response(null, { status: 302, headers: { Location: `${BASE}/boards.json?page=3` } }),
      json([board(3)], { headers: { ETag: '"p3"' } }),
    ]);
    const c = client(t.fetch, { enableCache: true });
    const first = await c.boards.listPage();
    await c.boards.listPage({ continuation: first.next! });
    expect((await c.boards.listPage({ continuation: first.next! })).items.map((b) => b.id)).toEqual(["3"]);
    expect(t.seen[3]!.headers["if-none-match"]).toBeUndefined();
    // The page-2 URL redirected, so it no longer serves its entry.
    expect((await failure(c.boards.listPage({ continuation: first.next! }, cacheOnly)) as FizzyError).code).toBe("cache_miss");
  });

  for (const [name, options] of [
    ["a caller header", { headers: { "X-Tenant": "t1" } }],
    ["configure", { configure: () => {} }],
  ] as Array<[string, RequestOptions]>) {
    it(`a call carrying ${name} gets no store validator, even where client middleware looks`, async () => {
      const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), json(board(1)), json(board(1))]);
      const c = client(t.fetch, { enableCache: true });
      const atMiddleware: Array<string | null> = [];
      c.use({ onRequest({ request }) { atMiddleware.push(request.headers.get("If-None-Match")); return undefined; } });
      await c.boards.get(1);
      await c.boards.get(1, options);
      expect(atMiddleware).toEqual([null, null]);
      expect(t.seen[1]!.headers["if-none-match"]).toBeUndefined();
    });
  }

  it("a write under cache-only answered 303 asks for no cache directive and is never turned into a GET", async () => {
    // A write's redirect is never followed (basecamp-sdk SPEC §13 "Redirect
    // Handling"), so no GET under the write's policy is ever sent.
    const t = scripted([
      () => new Response(null, { status: 303, headers: { Location: `${BASE}/boards/1.json`, "X-Request-Id": "req-303" } }),
      json(board(1)),
    ]);
    const error = await failure(client(t.fetch).boards.create({ name: "x" }, cacheOnly));
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("api_error");
    expect((error as FizzyError).httpStatus).toBe(303);
    expect(t.seen.map((s) => [s.method, s.headers["cache-control"]])).toEqual([["POST", undefined]]);
  });
});

describe("review round 2: a caller's validator across redirects, and eviction through one", () => {
  const moved = () => new Response(null, { status: 301, headers: { Location: `${BASE}/boards/2.json` } });

  it("a raw call's own If-None-Match follows a redirect, with the store off", async () => {
    const t = scripted([moved, new Response(null, { status: 304, headers: { ETag: '"mine"' } })]);
    const c = client(t.fetch);
    const get = c.GET as unknown as (path: string, init: { headers: Record<string, string> }) => Promise<{ response: Response }>;
    const { response } = await get("/boards/1.json", { headers: { "If-None-Match": '"mine"' } });
    expect(response.status).toBe(304);
    expect(t.seen.map((s) => s.headers["if-none-match"])).toEqual(['"mine"', '"mine"']);
  });

  it("a caller If-None-Match under defaultExecutor follows a redirect", async () => {
    const t = scripted([moved, json(board(2))]);
    const c = createFizzyClient({
      baseUrl: BASE,
      executor: defaultExecutor({ accessToken: "tok", baseUrl: BASE, fetch: t.fetch, enableRetry: false } as DefaultExecutorOptions),
      enableRetry: false,
    });
    await c.boards.get(1, { headers: { "If-None-Match": '"mine"' } });
    expect(t.seen.map((s) => s.headers["if-none-match"])).toEqual(['"mine"', '"mine"']);
  });

  it("the store's own validator is still dropped on the redirect hop", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), moved, json(board(2))]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await c.boards.get(1);
    expect(t.seen.slice(1).map((s) => s.headers["if-none-match"])).toEqual(['"a"', undefined]);
  });

  it("a revalidation redirected to a 403 removes the requested URL's entry", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), moved, json({ error: "forbidden" }, { status: 403 })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await failure(c.boards.get(1));
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
  });
});

describe("review round 2: a request's own conditional header under the store", () => {
  type RawGet = (path: string, init: { headers: Record<string, string> }) => Promise<{ response: Response }>;

  it("with no entry, a raw GET's own If-None-Match reaches the wire unchanged and nothing is stored", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"b"' } })]);
    const c = client(t.fetch, { enableCache: true });
    await (c.GET as unknown as RawGet)("/boards/1", { headers: { "If-None-Match": '"mine"' } });
    expect(t.seen[0]!.headers["if-none-match"]).toBe('"mine"');
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
  });

  it("with an entry, the caller's value is sent, not the store's, and the 304 comes back raw", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), new Response(null, { status: 304, headers: { ETag: '"mine"' } })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    const { response } = await (c.GET as unknown as RawGet)("/boards/1", { headers: { "If-None-Match": '"mine"' } });
    expect(t.seen[1]!.headers["if-none-match"]).toBe('"mine"');
    expect(response.status).toBe(304);
    expect(response.headers.get("X-From-Cache")).toBeNull();
    // The entry stands as stored.
    expect((await c.boards.get(1, cacheOnly)).name).toBe("Board 1");
  });

  it("a raw GET's own If-Modified-Since makes the store step aside too", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), new Response(null, { status: 304 })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    const { response } = await (c.GET as unknown as RawGet)("/boards/1", { headers: { "If-Modified-Since": "Mon, 07 Dec 2026 00:00:00 GMT" } });
    expect(t.seen[1]!.headers["if-none-match"]).toBeUndefined();
    expect(response.status).toBe(304);
  });

  it("the store's validator stays the store's on a retry: re-sent and its 304 answered from the entry", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json({ error: "busy" }, { status: 503, headers: { "Retry-After": "0" } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
    ]);
    const c = client(t.fetch, { enableCache: true, enableRetry: true });
    await c.boards.get(1);
    expect((await c.boards.get(1)).name).toBe("Board 1");
    expect(t.seen.slice(1).map((s) => s.headers["if-none-match"])).toEqual(['"a"', '"a"']);
  });
});

describe("review round 3: a raw call's own headers under the store", () => {
  type RawGet = (path: string, init: { headers: Record<string, string> }) => Promise<{ response: Response }>;

  it("a raw GET with a caller header gets no validator and replaces no entry", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json({ ...board(1), name: "Viewed" }, { headers: { ETag: '"v"' } }),
    ]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await (c.GET as unknown as RawGet)("/boards/1", { headers: { "X-View": "compact" } });
    expect(t.seen[1]!.headers["if-none-match"]).toBeUndefined();
    expect(t.seen[1]!.headers["x-view"]).toBe("compact");
    expect((await c.boards.get(1, cacheOnly)).name).toBe("Board 1");
  });

  it("a raw GET with a caller header stores nothing when there is no entry", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"v"' } })]);
    const c = client(t.fetch, { enableCache: true });
    await (c.GET as unknown as RawGet)("/boards/1", { headers: { "X-View": "compact" } });
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
  });

  it("a raw GET with a caller header stays aside on its retry", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json({ error: "busy" }, { status: 503, headers: { "Retry-After": "0" } }),
      json({ ...board(1), name: "Viewed" }, { headers: { ETag: '"v"' } }),
    ]);
    const c = client(t.fetch, { enableCache: true, enableRetry: true });
    await c.boards.get(1);
    await (c.GET as unknown as RawGet)("/boards/1", { headers: { "X-View": "compact" } });
    expect(t.seen.slice(1).map((s) => s.headers["if-none-match"])).toEqual([undefined, undefined]);
    expect((await c.boards.get(1, cacheOnly)).name).toBe("Board 1");
  });

  it("a raw GET without headers still goes through the store", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), new Response(null, { status: 304 })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    const { response } = await (c.GET as unknown as (p: string) => Promise<{ response: Response }>)("/boards/1");
    expect(t.seen[1]!.headers["if-none-match"]).toBe('"a"');
    expect(response.headers.get("X-From-Cache")).toBe("1");
  });
});

describe("review round 5: a custom fetch's own redirected flag", () => {
  const redirected = (response: Response) => {
    Object.defineProperty(response, "redirected", { value: true });
    return response;
  };

  it("a redirected 200 at the original URL is not stored, and evicts the entry", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      () => redirected(json(board(2), { headers: { ETag: '"b"' } })),
    ]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    expect((await c.boards.get(1)).name).toBe("Board 2");
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
  });

  it("a redirected 304 at the original URL does not replay the entry, and evicts it", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      () => redirected(new Response(null, { status: 304, headers: { ETag: '"a"' } })),
    ]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await failure(c.boards.get(1));
    expect(t.seen[1]!.headers["if-none-match"]).toBe('"a"');
    expect((await failure(c.boards.get(1, cacheOnly)) as FizzyError).code).toBe("cache_miss");
  });
});

describe("PR review: the default executor's directive, and cancellation before a local answer", () => {
  const dropping = (t: ReturnType<typeof scripted>, replace?: string) => {
    const sdk = defaultExecutor({ accessToken: "tok", baseUrl: BASE, fetch: t.fetch, enableRetry: false } as DefaultExecutorOptions);
    return createFizzyClient({
      baseUrl: BASE,
      enableRetry: false,
      // A wrapper that drops the directive the client set (or replaces it).
      executor: (request: ExecutorRequest) => {
        const headers = new Headers(request.headers);
        headers.delete("Cache-Control");
        if (replace) headers.set("Cache-Control", replace);
        return sdk({ ...request, headers });
      },
    });
  };

  it("sends only-if-cached for a cache-only GET handed over without it, so its 504 is cache_miss", async () => {
    const t = scripted([new Response(null, { status: 504 })]);
    const error = await failure(dropping(t).boards.get(1, cacheOnly));
    expect(t.seen[0]!.headers["cache-control"]).toBe("only-if-cached");
    expect((error as FizzyError).code).toBe("cache_miss");
  });

  it("sends no-cache for a network-only GET handed over without it", async () => {
    const t = scripted([json(board(1))]);
    await dropping(t).boards.get(1, networkOnly);
    expect(t.seen[0]!.headers["cache-control"]).toBe("no-cache");
  });

  it("keeps a Cache-Control the handed request carries", async () => {
    const t = scripted([json(board(1))]);
    await dropping(t, "max-age=0").boards.get(1, cacheOnly);
    expect(t.seen[0]!.headers["cache-control"]).toBe("max-age=0");
  });

  it("sends no directive on a non-GET whatever its options say", async () => {
    const t = scripted([json(board(1))]);
    const sdk = defaultExecutor({ accessToken: "tok", baseUrl: BASE, fetch: t.fetch, enableRetry: false } as DefaultExecutorOptions);
    await sdk({
      operation: { service: "Board", operation: "UpdateBoard", resourceType: "board", isMutation: true },
      method: "PATCH",
      url: `${BASE}/boards/1`,
      headers: new Headers(),
      body: null,
      idempotent: false,
      requestOptions: cacheOnly,
    } as ExecutorRequest);
    expect(t.seen[0]!.headers["cache-control"]).toBeUndefined();
  });

  const aborted = () => { const c = new AbortController(); c.abort(); return c.signal; };
  const isAbort = (error: unknown) => (error as Error)?.name === "AbortError";

  it("a cache-only hit under an aborted signal rejects with the abort, not the stored board", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    expect(isAbort(await failure(c.boards.get(1, { ...cacheOnly, signal: aborted() })))).toBe(true);
    expect(t.seen).toHaveLength(1);
  });

  it("a cold cache-only read under an aborted signal rejects with the abort, not cache_miss", async () => {
    const t = scripted([]);
    const error = await failure(client(t.fetch, { enableCache: true }).boards.get(1, { ...cacheOnly, signal: aborted() }));
    expect(isAbort(error)).toBe(true);
    expect(t.seen).toHaveLength(0);
  });

  it("a cache-only follow-up page read under an aborted signal rejects with the abort", async () => {
    const link = `<${BASE}/boards.json?page=2>; rel="next"`;
    const t = scripted([json([board(1)], { headers: { ETag: '"p1"', Link: link } }), json([board(2)], { headers: { ETag: '"p2"' } })]);
    const c = client(t.fetch, { enableCache: true });
    const first = await c.boards.listPage();
    await c.boards.listPage({ continuation: first.next! });
    const error = await failure(c.boards.listPage({ continuation: first.next! }, { ...cacheOnly, signal: aborted() }));
    expect(isAbort(error)).toBe(true);
  });

  it("a cache-only walk cancelled after its first page rejects with the abort on the next", async () => {
    const link = `<${BASE}/boards.json?page=2>; rel="next"`;
    const t = scripted([json([board(1)], { headers: { ETag: '"p1"', Link: link } }), json([board(2)], { headers: { ETag: '"p2"' } })]);
    const controller = new AbortController();
    const c = client(t.fetch, {
      enableCache: true,
      hooks: { onRequestEnd: () => { if (stage === "walk") controller.abort(); } },
    });
    let stage = "fill";
    await c.boards.list();
    stage = "walk";
    const error = await failure(c.boards.list(undefined, { ...cacheOnly, signal: controller.signal }));
    expect(isAbort(error)).toBe(true);
    expect(t.seen).toHaveLength(2);
  });
});

describe("PR review: a local answer honours the request's own signal", () => {
  const cancelling = (c: ReturnType<typeof client>) => {
    // A client middleware that puts an already-aborted signal on the request.
    const controller = new AbortController();
    controller.abort();
    c.use({ onRequest: ({ request }) => new Request(request, { signal: controller.signal }) });
    return c;
  };

  it("a cache-only hit whose request a middleware cancelled rejects with the abort", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } })]);
    const c = client(t.fetch, { enableCache: true });
    await c.boards.get(1);
    const error = await failure(cancelling(c).boards.get(1, cacheOnly));
    expect((error as Error).name).toBe("AbortError");
    expect(t.seen).toHaveLength(1);
  });

  it("a cold cache-only read whose request a middleware cancelled rejects with the abort, not cache_miss", async () => {
    const t = scripted([]);
    const error = await failure(cancelling(client(t.fetch, { enableCache: true })).boards.get(1, cacheOnly));
    expect((error as Error).name).toBe("AbortError");
  });

  it("a stepped-aside cache-only call whose request a middleware cancelled rejects with the abort, not cache_miss", async () => {
    const t = scripted([]);
    const c = cancelling(client(t.fetch, { enableCache: true }));
    const error = await failure(c.boards.get(1, { ...cacheOnly, headers: { "X-View": "compact" } }));
    expect((error as Error).name).toBe("AbortError");
  });
});

describe("PR review: a cache-only miss survives a middleware that copies the response", () => {
  const copies: Array<[string, (r: Response) => Response]> = [
    ["clone()", (r) => r.clone()],
    ["new Response(body, response)", (r) => new Response(r.body, r)],
  ];
  for (const [how, copy] of copies) {
    it(`the store's local miss is cache_miss, not retryable, sent nowhere, under a middleware's ${how}`, async () => {
      const t = scripted([]);
      const c = client(t.fetch, { enableCache: true, enableRetry: true });
      c.use({ onResponse: ({ response }) => copy(response) });
      const error = await failure(c.boards.get(1, cacheOnly)) as FizzyError;
      expect(error.code).toBe("cache_miss");
      expect(error.retryable).toBe(false);
      expect(t.seen).toHaveLength(0);
    });

    it(`a 504 answering only-if-cached is cache_miss, sent once, under a middleware's ${how}`, async () => {
      const t = scripted([new Response(null, { status: 504 }), json(board(1))]);
      const c = client(t.fetch, { enableRetry: true });
      c.use({ onResponse: ({ response }) => copy(response) });
      const error = await failure(c.boards.get(1, cacheOnly)) as FizzyError;
      expect(error.code).toBe("cache_miss");
      expect(error.retryable).toBe(false);
      expect(t.seen).toHaveLength(1);
    });
  }

  it("a 504 to a default read is a retryable api_error, even carrying the SDK's miss header from the wire", async () => {
    const forged = () => new Response(null, { status: 504, headers: { "X-Fizzy-Cache-Miss": "only-if-cached" } });
    for (const extra of [{}, { enableCache: true }]) {
      const t = scripted([forged()]);
      const c = client(t.fetch, extra);
      c.use({ onResponse: ({ response }) => response.clone() });
      const error = await failure(c.boards.get(1)) as FizzyError;
      expect(error.code).toBe("api_error");
      expect(error.retryable).toBe(true);
    }
  });
});
