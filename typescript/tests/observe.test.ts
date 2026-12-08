/**
 * Reactive reads and revalidated responses (basecamp-sdk SPEC §13 "Reactive
 * reads", "Revalidated responses"), ported from basecamp-sdk's tests of the
 * same behaviour (typescript/tests/executor.test.ts, request-options.test.ts,
 * observe-pages.test.ts) onto fizzy's boards: `client.observe` and
 * `client.observePages` over an app executor's cache and over the ETag store,
 * and an executor's `markNotModified`.
 */
import { describe, it, expect } from "vitest";
import { getEventListeners } from "node:events";
import {
  CACHE_POLICY,
  CacheMissError,
  createFizzyClient,
  FizzyError,
  isNotModified,
  markNotModified,
  type ExecutorRequest,
  type FizzyClient,
  type FizzyClientOptions,
  type FizzyHooks,
  type Observed,
  type ObservedPages,
  type RequestExecutor,
  type RequestOptions,
} from "../src/index.js";
import { observePages } from "../src/cache/cache-policy.js";

const ORIGIN = "https://fizzy.example.test";
const BASE = `${ORIGIN}/999`;

const board = (id: number, name = `Board ${id}`) => ({
  id: String(id),
  name,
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

const next = (page: number) => ({ Link: `<${BASE}/boards.json?page=${page}>; rel="next"` });
const isPage2 = (url: string) => new URL(url).searchParams.get("page") === "2";

const failure = (promise: Promise<unknown>): Promise<unknown> => promise.then(
  () => { throw new Error("expected the call to fail"); },
  (error: unknown) => error,
);

/** A client on an app executor. */
const onExecutor = (executor: RequestExecutor, extra: Partial<FizzyClientOptions> = {}) =>
  createFizzyClient({ baseUrl: BASE, executor, ...extra });

/** A client on the default stack over a fake transport. */
const onFetch = (fetch: (r: Request) => Promise<Response>, extra: Partial<FizzyClientOptions> = {}) =>
  createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch, enableRetry: false, ...extra });

/** A transport that answers `responses` in order and records what it was handed. */
function scripted(responses: Array<Response | ((r: Request) => Response)>) {
  const seen: Array<{ url: string; headers: Record<string, string> }> = [];
  let i = 0;
  const fetch = async (request: Request): Promise<Response> => {
    seen.push({ url: request.url, headers: Object.fromEntries(request.headers) });
    const next = responses[i++];
    if (!next) throw new Error(`unexpected send: ${request.method} ${request.url}`);
    const response = typeof next === "function" ? next(request) : next;
    if (!response.url) Object.defineProperty(response, "url", { value: request.url });
    return response;
  };
  return { seen, fetch };
}

async function collect<T>(iterable: AsyncIterable<Observed<T>>): Promise<{ emissions: Observed<T>[]; error?: unknown }> {
  const emissions: Observed<T>[] = [];
  try {
    for await (const e of iterable) emissions.push(e);
  } catch (error) {
    return { emissions, error };
  }
  return { emissions };
}

/**
 * A caching executor: stores only what a network-only read (Cache-Control:
 * no-cache) brings back, and answers only-if-cached from the store or with
 * CacheMissError.
 */
function cachingExecutor(network: (request: ExecutorRequest) => Response | Promise<Response>) {
  const store = new Map<string, string>();
  const seen: ExecutorRequest[] = [];
  const executor: RequestExecutor = async (request) => {
    seen.push(request);
    if (request.headers.get("Cache-Control") === "only-if-cached") {
      const hit = store.get(request.url);
      if (hit === undefined) throw new CacheMissError();
      return json(JSON.parse(hit));
    }
    const response = await network(request);
    if (response.ok && request.headers.get("Cache-Control") === "no-cache") store.set(request.url, await response.clone().text());
    return response;
  };
  return { seen, store, executor };
}

const getBoard = (c: FizzyClient, id = 1) => (o: RequestOptions) => c.boards.get(id, o);

// ---------------------------------------------------------------------------
// markNotModified / isNotModified
// ---------------------------------------------------------------------------

describe("markNotModified and isNotModified", () => {
  it("marks the same response, invisibly, and reads it back", () => {
    const response = json(board(1));
    expect(isNotModified(response)).toBe(false);
    expect(markNotModified(response)).toBe(response);
    expect(isNotModified(response)).toBe(true);
    expect(Object.keys(response)).toEqual([]);
    // Marking twice is harmless.
    expect(isNotModified(markNotModified(response))).toBe(true);
  });

  it("is a shared symbol in fizzy's namespace, so another copy of the SDK reads the same mark", () => {
    const response = markNotModified(json(board(1)));
    expect((response as unknown as Record<symbol, unknown>)[Symbol.for("@37signals/fizzy.notModified")]).toBe(true);
  });

  it("rides on the response, not on a clone or a rebuilt one", () => {
    const response = markNotModified(json(board(1)));
    expect(isNotModified(response.clone())).toBe(false);
    expect(isNotModified(new Response(response.body, response))).toBe(false);
  });
});

// ---------------------------------------------------------------------------
// The request hooks report an executor's revalidation as fromCache
// ---------------------------------------------------------------------------

describe("the request hooks report an executor's notModified as fromCache", () => {
  /** onRequestEnd's [status, fromCache] for each execute. */
  function ends() {
    const seen: Array<[number, boolean]> = [];
    const hooks: FizzyHooks = { onRequestEnd: (_info, result) => { seen.push([result.statusCode, result.fromCache]); } };
    return { seen, hooks };
  }

  it("on a GET answered 2xx", async () => {
    const { seen, hooks } = ends();
    await onExecutor(async () => markNotModified(json(board(1))), { hooks }).boards.get(1);
    expect(seen).toEqual([[200, true]]);
  });

  it("on a walk's follow-up page, which the client observes itself", async () => {
    const { seen, hooks } = ends();
    const c = onExecutor(async (r) =>
      isPage2(r.url) ? markNotModified(json([board(2)])) : json([board(1)], { headers: next(2) }),
      { hooks },
    );
    const boards = await c.boards.list();
    expect(boards.map((b) => b.id)).toEqual(["1", "2"]);
    expect(seen).toEqual([[200, false], [200, true]]);
  });

  it("not without the flag", async () => {
    const { seen, hooks } = ends();
    await onExecutor(async () => json(board(1)), { hooks }).boards.get(1);
    expect(seen).toEqual([[200, false]]);
  });

  it("not on a mutation, whatever the flag", async () => {
    const { seen, hooks } = ends();
    await onExecutor(async () => markNotModified(json(board(1), { status: 201 })), { hooks }).boards.create({ name: "B" });
    expect(seen).toEqual([[201, false]]);
  });

  it("not on a GET answered outside 2xx, whatever the flag", async () => {
    const { seen, hooks } = ends();
    const c = onExecutor(async () => markNotModified(json({ error: "gone" }, { status: 404 })), { hooks });
    expect((await failure(c.boards.get(1)) as FizzyError).code).toBe("not_found");
    expect(seen).toEqual([[404, false]]);
  });

  it("a returned 304 stays api_error, and the flag changes nothing the hooks report", async () => {
    const run = async (flag: boolean) => {
      const { seen, hooks } = ends();
      const c = onExecutor(async () => {
        const response = new Response(null, { status: 304 });
        return flag ? markNotModified(response) : response;
      }, { hooks });
      const error = await failure(c.boards.get(1)) as FizzyError;
      return { code: error.code, status: error.httpStatus, seen };
    };
    const flagged = await run(true);
    expect([flagged.code, flagged.status]).toEqual(["api_error", 304]);
    expect(flagged).toEqual(await run(false));
  });
});

// ---------------------------------------------------------------------------
// observe over an app executor's cache
// ---------------------------------------------------------------------------

describe("observe over an app executor's cache", () => {
  it("the first observe emits [network]; the second, after the network pass stored, emits [cache, network]", async () => {
    let n = 0;
    const t = cachingExecutor(() => json(board(1, `v${++n}`)));
    const c = onExecutor(t.executor);

    const first = await collect(c.observe(getBoard(c)));
    expect(first.emissions.map((e) => [e.source, e.value.name])).toEqual([["network", "v1"]]);

    const second = await collect(c.observe(getBoard(c)));
    expect(second.emissions.map((e) => [e.source, e.value.name, e.notModified])).toEqual([
      ["cache", "v1", false],
      ["network", "v2", false],
    ]);
    expect(t.seen.map((r) => r.headers.get("Cache-Control"))).toEqual(["only-if-cached", "no-cache", "only-if-cached", "no-cache"]);
    expect(t.seen.map((r) => r.requestOptions.values?.[CACHE_POLICY])).toEqual(["cache-only", "network-only", "cache-only", "network-only"]);
  });

  it("a network error after the cache emission keeps it and ends with the error", async () => {
    let n = 0;
    const t = cachingExecutor(() => (++n === 1 ? json(board(1)) : json({ error: "busy" }, { status: 503 })));
    const c = onExecutor(t.executor);
    await c.boards.get(1, { values: { [CACHE_POLICY]: "network-only" } });
    const { emissions, error } = await collect(c.observe(getBoard(c)));
    expect(emissions.map((e) => e.source)).toEqual(["cache"]);
    expect(error).toBeInstanceOf(FizzyError);
  });

  it("passes the caller's options through with the policy replaced", async () => {
    const t = cachingExecutor(() => json(board(1)));
    const c = onExecutor(t.executor);
    await c.boards.get(1, { values: { [CACHE_POLICY]: "network-only" } });
    const mine = Symbol("mine");
    await collect(c.observe(getBoard(c), { values: { [mine]: "kept", [CACHE_POLICY]: "cache-only" }, headers: { "X-Tag": "t" } }));
    expect(t.seen.slice(1).map((r) => [r.requestOptions.values?.[CACHE_POLICY], r.requestOptions.values?.[mine], r.headers.get("X-Tag")])).toEqual([
      ["cache-only", "kept", "t"],
      ["network-only", "kept", "t"],
    ]);
  });

  it("refuses options a call would refuse, on the stream's first step, before anything is read", async () => {
    const t = cachingExecutor(() => json(board(1)));
    const c = onExecutor(t.executor);
    const { emissions, error } = await collect(c.observe(getBoard(c), { headers: { Authorization: "x" } }));
    expect(emissions).toEqual([]);
    expect((error as FizzyError).code).toBe("usage");
    expect(t.seen).toHaveLength(0);
  });

  const hanging = (onAbort: () => void) =>
    cachingExecutor((request) =>
      new Promise<Response>((_, reject) => {
        request.signal!.addEventListener("abort", () => { onAbort(); reject(request.signal!.reason); });
      }),
    );

  it("leaving the loop after the cache emission aborts the network request in flight", async () => {
    let aborted = false;
    const t = hanging(() => { aborted = true; });
    t.store.set(`${BASE}/boards/1`, JSON.stringify(board(1)));
    const c = onExecutor(t.executor);
    const iterator = c.observe(getBoard(c))[Symbol.asyncIterator]();
    expect((await iterator.next()).value?.source).toBe("cache");
    const pending = iterator.next();
    await new Promise((r) => setTimeout(r, 0));
    await iterator.return!();
    await expect(pending).rejects.toBeDefined();
    expect(aborted).toBe(true);
  });

  it("an AbortSignal in the options cancels the request in flight", async () => {
    let aborted = false;
    const t = hanging(() => { aborted = true; });
    t.store.set(`${BASE}/boards/1`, JSON.stringify(board(1)));
    const c = onExecutor(t.executor);
    const controller = new AbortController();
    const result = collect(c.observe(getBoard(c), { signal: controller.signal }));
    await new Promise((r) => setTimeout(r, 10));
    controller.abort();
    const { emissions, error } = await result;
    expect(emissions.map((e) => e.source)).toEqual(["cache"]);
    expect(error).toBeDefined();
    expect(aborted).toBe(true);
  });

  it("an abort during the cache pass ends the stream; no network pass starts", async () => {
    const controller = new AbortController();
    const seen: ExecutorRequest[] = [];
    const c = onExecutor(async (request) => {
      seen.push(request);
      controller.abort();
      throw controller.signal.reason;
    });
    const iterator = c.observe(getBoard(c), { signal: controller.signal })[Symbol.asyncIterator]();
    const error = await iterator.next().then(() => undefined, (e: unknown) => e);
    expect(error).toBe(controller.signal.reason);
    expect(seen.map((r) => r.headers.get("Cache-Control"))).toEqual(["only-if-cached"]);
  });

  it("a network answer arriving after return() is not emitted (a rejection, if any, is the abort)", async () => {
    let release!: () => void;
    const held = new Promise<void>((resolve) => { release = resolve; });
    const c = onExecutor(async (request) => {
      if (request.headers.get("Cache-Control") === "only-if-cached") throw new CacheMissError();
      await held; // ignores the abort, as an executor may
      return json(board(1));
    });
    const iterator = c.observe(getBoard(c))[Symbol.asyncIterator]();
    const pending = iterator.next();
    await new Promise((resolve) => setImmediate(resolve));
    await iterator.return!();
    release();
    const result = await pending.then((r) => r, () => ({ done: true, value: undefined }));
    expect(result.done).toBe(true);
  });

  it("a finished stream leaves no listener on the caller's signal, and aborts none it handed out", async () => {
    const t = cachingExecutor(() => json(board(1)));
    const c = onExecutor(t.executor);
    await c.boards.get(1, { values: { [CACHE_POLICY]: "network-only" } });
    const controller = new AbortController();
    const { emissions } = await collect(c.observe(getBoard(c), { signal: controller.signal }));
    expect(emissions.map((e) => e.source)).toEqual(["cache", "network"]);
    expect(getEventListeners(controller.signal, "abort")).toHaveLength(0);
    // A completed request's signal never reports a cancellation afterwards.
    expect(t.seen.slice(1).map((r) => r.signal?.aborted)).toEqual([false, false]);

    const pages = onExecutor(async () => json([board(1)]));
    for await (const _ of pagesOf(pages, { signal: controller.signal })) { /* drain */ }
    expect(getEventListeners(controller.signal, "abort")).toHaveLength(0);
  });

  it("an executor's own throw: no cache emission on the cache pass; on the network pass it ends the stream as itself", async () => {
    const thrown = new Error("the app's own");
    const c = onExecutor(async () => { throw thrown; });
    const { emissions, error } = await collect(c.observe(getBoard(c)));
    expect(emissions).toEqual([]);
    expect(error).toBe(thrown);
  });

  it("observePages: the network pass's error is the executor's same instance", async () => {
    const thrown = new Error("the app's own");
    const c = onExecutor(async () => { throw thrown; });
    const { emitted, error } = await collectPages(pagesOf(c));
    expect(emitted).toEqual([]);
    expect(error).toBe(thrown);
  });

  it("a forAccount client observes too", async () => {
    const t = cachingExecutor(() => json(board(1)));
    const c = onExecutor(t.executor).forAccount("123");
    const { emissions } = await collect(c.observe(getBoard(c)));
    expect(emissions.map((e) => e.source)).toEqual(["network"]);
    expect(t.seen.map((r) => r.headers.get("Cache-Control"))).toEqual(["only-if-cached", "no-cache"]);
  });
});

// ---------------------------------------------------------------------------
// observe counts an executor's notModified as the store's 304
// ---------------------------------------------------------------------------

describe("observe counts an executor's notModified as the store's 304", () => {
  /** Network answers for board 1, in turn; a "304" is the stored 200, flagged. */
  const answering = (...answers: Array<"200" | "304">) => {
    let n = 0;
    return cachingExecutor(() => {
      const answer = answers[Math.min(n++, answers.length - 1)];
      return answer === "304" ? markNotModified(json(board(1))) : json(board(1));
    });
  };

  it("a network pass whose GET came back flagged is notModified", async () => {
    const t = answering("200", "304");
    const c = onExecutor(t.executor);
    await c.boards.get(1, { values: { [CACHE_POLICY]: "network-only" } });
    const { emissions } = await collect(c.observe(getBoard(c)));
    expect(emissions.map((e) => [e.source, e.notModified])).toEqual([["cache", false], ["network", true]]);
  });

  it("a client the executor calls with the forwarded options is not counted toward the pass", async () => {
    const t = answering("200", "304");
    // A fresh GET through another client: counted, it would make the pass false.
    const inner = onExecutor(async () => json(board(2)));
    const signals: Array<[AbortSignal | undefined, AbortSignal | undefined]> = [];
    const c = onExecutor(async (r) => {
      signals.push([r.signal, r.requestOptions.signal]);
      await inner.boards.get(2, r.requestOptions);
      return t.executor(r);
    });
    await c.boards.get(1, { values: { [CACHE_POLICY]: "network-only" } });
    const { emissions } = await collect(c.observe(getBoard(c)));
    expect(emissions.map((e) => [e.source, e.notModified])).toEqual([["cache", false], ["network", true]]);
    // The network pass's execute got one signal, in both places.
    const [signal, inOptions] = signals.at(-1)!;
    expect(signal).toBeInstanceOf(AbortSignal);
    expect(inOptions).toBe(signal);
  });

  it("outside a pass the executor gets the call's own signal", async () => {
    const controller = new AbortController();
    const seen: ExecutorRequest[] = [];
    await onExecutor(async (r) => { seen.push(r); return json(board(1)); }).boards.get(1, { signal: controller.signal });
    expect(seen[0]!.signal).toBe(controller.signal);
    expect(seen[0]!.requestOptions.signal).toBe(controller.signal);
  });

  it("a fresh answer is not", async () => {
    const t = answering("200");
    const c = onExecutor(t.executor);
    const { emissions } = await collect(c.observe(getBoard(c)));
    expect(emissions.map((e) => [e.source, e.notModified])).toEqual([["network", false]]);
  });

  it("one unflagged GET among flagged ones makes the pass not notModified", async () => {
    let n = 0;
    const c = onExecutor(async (r) => {
      if (r.headers.get("Cache-Control") === "only-if-cached") throw new CacheMissError();
      n++;
      return markNotModified(json(board(r.url.includes("/2") ? 2 : 1)));
    });
    const both = (o: RequestOptions) => Promise.all([c.boards.get(1, o), c.boards.get(2, o)]);
    expect((await collect(c.observe(both))).emissions.map((e) => e.notModified)).toEqual([true]);

    const mixed = onExecutor(async (r) => {
      if (r.headers.get("Cache-Control") === "only-if-cached") throw new CacheMissError();
      return r.url.includes("/2") ? json(board(2)) : markNotModified(json(board(1)));
    });
    const read = (o: RequestOptions) => Promise.all([mixed.boards.get(1, o), mixed.boards.get(2, o)]);
    expect((await collect(mixed.observe(read))).emissions.map((e) => e.notModified)).toEqual([false]);
    expect(n).toBe(2);
  });

  it("a GET whose execute threw counts as no revalidation, even when the read recovers", async () => {
    const c = onExecutor(async (r) => {
      if (r.headers.get("Cache-Control") === "only-if-cached") throw new CacheMissError();
      if (r.url.includes("/2")) throw new Error("connection reset");
      return markNotModified(json(board(1)));
    });
    const read = async (o: RequestOptions) => {
      await c.boards.get(2, o).catch(() => undefined);
      return c.boards.get(1, o);
    };
    expect((await collect(c.observe(read))).emissions.map((e) => e.notModified)).toEqual([false]);
  });

  it("a read that sent nothing is not notModified", async () => {
    const c = onExecutor(async () => markNotModified(json(board(1))));
    const { emissions } = await collect(c.observe(async () => "nothing sent"));
    expect(emissions.map((e) => [e.source, e.notModified])).toEqual([["cache", false], ["network", false]]);
  });
});

// ---------------------------------------------------------------------------
// observe over the SDK's ETag store
// ---------------------------------------------------------------------------

describe("observe over the SDK's ETag store", () => {
  const run = async <T>(stream: AsyncIterable<Observed<T>>) => {
    const out: Array<[string, boolean]> = [];
    for await (const e of stream) out.push([e.source, e.notModified]);
    return out;
  };

  it("on a warm store emits cache then network, with one send carrying the validator", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), new Response(null, { status: 304 })]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    const sources: string[] = [];
    for await (const emission of c.observe(getBoard(c))) {
      expect(emission.value.id).toBe("1");
      sources.push(emission.source);
    }
    expect(sources).toEqual(["cache", "network"]);
    expect(t.seen).toHaveLength(2);
    expect(t.seen[1]!.headers["if-none-match"]).toBe('"a"');
  });

  it("reports notModified when the store answered a 304, and not when the origin sent a new body", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
      json(board(1), { headers: { ETag: '"b"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    expect(await run(c.observe(getBoard(c)))).toEqual([["cache", false], ["network", true]]);
    expect(await run(c.observe(getBoard(c)))).toEqual([["cache", false], ["network", false]]);
  });

  it("over a walk reports notModified only when every page was a 304", async () => {
    const t = scripted([
      json([board(1)], { headers: { ETag: '"p1"', ...next(2) } }),
      json([board(2)], { headers: { ETag: '"p2"' } }),
      new Response(null, { status: 304, headers: { ETag: '"p1"' } }),
      json([board(3)], { headers: { ETag: '"p3"' } }),
      new Response(null, { status: 304, headers: { ETag: '"p1"' } }),
      new Response(null, { status: 304, headers: { ETag: '"p3"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.list();
    expect(await run(c.observe((o) => c.boards.list(undefined, o)))).toEqual([["cache", false], ["network", false]]);
    expect(await run(c.observe((o) => c.boards.list(undefined, o)))).toEqual([["cache", false], ["network", true]]);
  });

  it("with a caller header: the cache pass sends nothing, and the network pass's 304 is the caller's own, an api_error", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), new Response(null, { status: 304 })]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    const out: Array<[string, boolean]> = [];
    const error = await (async () => {
      for await (const e of c.observe(getBoard(c), { headers: { "X-Tenant": "t1" } })) out.push([e.source, e.notModified]);
    })().catch((e: unknown) => e);
    // The store stepped aside, so the caller's 304 is its own: api_error, not a revalidation.
    expect(out).toEqual([]);
    expect((error as FizzyError).httpStatus).toBe(304);
    expect(t.seen).toHaveLength(2);
    expect(t.seen[1]!.headers["if-none-match"]).toBeUndefined();
  });

  it("a GET the store stepped aside for counts as no revalidation", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
      json(board(2)),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    // Board 1 revalidates through the store; board 2 carries configure, so the store steps aside.
    const read = async (o: RequestOptions) => [await c.boards.get(1, o), await c.boards.get(2, { ...o, configure: () => {} })];
    expect(await run(c.observe(read))).toEqual([["network", false]]);
  });

  it("a redirected 304 is not a revalidation: the store refuses to answer it (fizzy's redirect refusal)", async () => {
    // Board 1 is stored; on the network pass its request redirects on the
    // origin and the target answers 304. The store answers neither a
    // redirected answer nor one for another URL, so that GET fails, and the
    // read, which catches it, then revalidates board 2 cleanly.
    const redirected = (r: Request) =>
      r.url.endsWith("/boards/1")
        ? new Response(null, { status: 302, headers: { Location: `${BASE}/boards/9` } })
        : new Response(null, { status: 304, headers: { ETag: '"a"' } });
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json(board(2), { headers: { ETag: '"b"' } }),
      redirected,
      redirected,
      new Response(null, { status: 304, headers: { ETag: '"b"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await c.boards.get(2);
    const errors: unknown[] = [];
    const read = async (o: RequestOptions) => {
      await c.boards.get(1, { ...o, values: { ...o.values } }).catch((e: unknown) => { errors.push(e); });
      return c.boards.get(2, o);
    };
    const out: Array<[string, boolean]> = [];
    for await (const e of c.observe(read, { values: {} })) {
      if (e.source === "network") out.push([e.source, e.notModified]);
    }
    expect(t.seen.slice(2).map((s) => s.url)).toEqual([
      `${BASE}/boards/1`, `${BASE}/boards/9`, `${BASE}/boards/2`,
    ]);
    expect((errors[0] as FizzyError).httpStatus).toBe(304);
    expect(out).toEqual([["network", false]]);
  });

  it("the same read without the redirect is notModified (the control for the test above)", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json(board(2), { headers: { ETag: '"b"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
      new Response(null, { status: 304, headers: { ETag: '"b"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await c.boards.get(2);
    const read = async (o: RequestOptions) => [await c.boards.get(1, o), await c.boards.get(2, o)];
    expect(await run(c.observe(read))).toEqual([["cache", false], ["network", true]]);
  });

  it("counts the answer a retried GET finally got: a 503 then a store 304 is notModified", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json({ error: "busy" }, { status: 503, headers: { "Retry-After": "0" } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
      json({ error: "busy" }, { status: 503, headers: { "Retry-After": "0" } }),
      json(board(1, "changed"), { headers: { ETag: '"b"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true, enableRetry: true });
    await c.boards.get(1);
    expect(await run(c.observe(getBoard(c)))).toEqual([["cache", false], ["network", true]]);
    expect(t.seen[2]!.headers["if-none-match"]).toBe('"a"');
    // And a 503 then a fresh 200 is not.
    expect(await run(c.observe(getBoard(c)))).toEqual([["cache", false], ["network", false]]);
  });

  it("without a store or an executor there is one emission, never notModified, even for a marked response", async () => {
    const t = scripted([markNotModified(json(board(1)))]);
    const c = onFetch(t.fetch);
    expect(await run(c.observe(getBoard(c)))).toEqual([["network", false]]);
    expect(t.seen).toHaveLength(1);
    expect(t.seen[0]!.headers["cache-control"]).toBe("no-cache");
  });

  it("a marked response from the transport under the store is not a revalidation", async () => {
    const t = scripted([json(board(1), { headers: { ETag: '"a"' } }), markNotModified(json(board(1), { headers: { ETag: '"a"' } }))]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    expect(await run(c.observe(getBoard(c)))).toEqual([["cache", false], ["network", false]]);
  });
});

// ---------------------------------------------------------------------------
// observePages
// ---------------------------------------------------------------------------

type Shape = { source: string; complete: boolean; ids: string[][] };
const shape = (e: ObservedPages<{ id: string }>): Shape => ({
  source: e.source,
  complete: e.complete,
  ids: e.pages.map((p) => p.items.map((i) => i.id)),
});

async function collectPages(stream: AsyncIterable<ObservedPages<{ id: string }>>): Promise<{ emitted: Shape[]; error?: unknown }> {
  const emitted: Shape[] = [];
  try {
    for await (const e of stream) emitted.push(shape(e));
    return { emitted };
  } catch (error) {
    return { emitted, error };
  }
}

const pagesOf = (client: FizzyClient, options?: RequestOptions) =>
  client.observePages((continuation, o) => client.boards.listPage({ continuation }, o), options);

describe("observePages under an app executor", () => {
  it("emits the cached prefix when page 2 misses, then every page from the network", async () => {
    const seen: Array<{ url: string; policy: unknown }> = [];
    const client = onExecutor(async (r) => {
      const policy = r.requestOptions.values?.[CACHE_POLICY];
      seen.push({ url: r.url, policy });
      if (policy === "cache-only") {
        return isPage2(r.url) ? new Response(null, { status: 504 }) : json([board(1)], { headers: next(2) });
      }
      return isPage2(r.url) ? json([board(2), board(3)]) : json([board(1)], { headers: next(2) });
    });

    const { emitted, error } = await collectPages(pagesOf(client));

    expect(error).toBeUndefined();
    expect(emitted).toEqual([
      { source: "cache", complete: false, ids: [["1"]] },
      { source: "network", complete: true, ids: [["1"], ["2", "3"]] },
    ]);
    expect(seen.map((s) => s.policy)).toEqual(["cache-only", "cache-only", "network-only", "network-only"]);
  });

  it("marks a cached list complete when every page hit", async () => {
    const client = onExecutor(async (r) => (isPage2(r.url) ? json([board(2)]) : json([board(1)], { headers: next(2) })));
    const { emitted } = await collectPages(pagesOf(client));
    expect(emitted.map((e) => [e.source, e.complete])).toEqual([["cache", true], ["network", true]]);
  });

  it("ends with the network error after the cache emission, which stands", async () => {
    const client = onExecutor(async (r) => {
      if (r.requestOptions.values?.[CACHE_POLICY] === "cache-only") return json([board(1)]);
      return json({ error: "gone" }, { status: 404 });
    });
    const { emitted, error } = await collectPages(pagesOf(client));
    expect(emitted).toEqual([{ source: "cache", complete: true, ids: [["1"]] }]);
    expect((error as FizzyError).code).toBe("not_found");
  });

  it("cancels the network read in flight when the stream is closed", async () => {
    let aborted = false;
    const client = onExecutor((r) => {
      if (r.requestOptions.values?.[CACHE_POLICY] === "cache-only") return Promise.resolve(json([board(1)]));
      return new Promise<Response>((_resolve, reject) => {
        r.signal?.addEventListener("abort", () => {
          aborted = true;
          reject(r.signal!.reason);
        });
      });
    });

    const iterator = pagesOf(client)[Symbol.asyncIterator]();
    expect((await iterator.next()).value?.source).toBe("cache");
    const pending = iterator.next();
    await new Promise((resolve) => setTimeout(resolve, 10));
    await iterator.return!();

    expect(aborted).toBe(true);
    const settled = await pending.then((r) => r, (e: unknown) => e);
    expect(settled instanceof Error ? settled.name : settled).toEqual(
      settled instanceof Error ? "AbortError" : { done: true, value: undefined },
    );
  });

  it("an abort during the cache pass ends the stream; no network pass starts", async () => {
    const controller = new AbortController();
    const seen: ExecutorRequest[] = [];
    const client = onExecutor(async (r) => {
      seen.push(r);
      controller.abort();
      throw controller.signal.reason;
    });
    const { emitted, error } = await collectPages(pagesOf(client, { signal: controller.signal }));
    expect(emitted).toEqual([]);
    expect(error).toBe(controller.signal.reason);
    expect(seen).toHaveLength(1);
  });

  it("notModified: true when every page of the walk came back flagged; a cache emission is false", async () => {
    const client = onExecutor(async (r) => {
      const page = isPage2(r.url) ? json([board(2)]) : json([board(1)], { headers: next(2) });
      return r.requestOptions.values?.[CACHE_POLICY] === "cache-only" ? page : markNotModified(page);
    });
    const seen: Array<[string, boolean]> = [];
    for await (const e of pagesOf(client)) seen.push([e.source, e.notModified]);
    expect(seen).toEqual([["cache", false], ["network", true]]);
  });

  it("notModified: one fresh page makes it false", async () => {
    const client = onExecutor(async (r) => {
      if (r.requestOptions.values?.[CACHE_POLICY] === "cache-only") return new Response(null, { status: 504 });
      return isPage2(r.url) ? json([board(2)]) : markNotModified(json([board(1)], { headers: next(2) }));
    });
    const seen: Array<[string, boolean]> = [];
    for await (const e of pagesOf(client)) seen.push([e.source, e.notModified]);
    expect(seen).toEqual([["network", false]]);
  });
});

describe("observePages on the default stack", () => {
  it("without a store or an executor emits the network walk alone, sending no only-if-cached", async () => {
    const sent: Request[] = [];
    const client = onFetch(async (request) => {
      sent.push(request);
      const response = isPage2(request.url) ? json([board(2)]) : json([board(1)], { headers: next(2) });
      Object.defineProperty(response, "url", { value: request.url });
      return response;
    });
    const { emitted } = await collectPages(pagesOf(client));
    expect(emitted).toEqual([{ source: "network", complete: true, ids: [["1"], ["2"]] }]);
    expect(sent.map((r) => r.headers.get("Cache-Control"))).toEqual(["no-cache", "no-cache"]);
  });

  it("with the ETag store keeps a stored page 1 when page 2 was never stored", async () => {
    const sent: string[] = [];
    const client = onFetch(async (request) => {
      sent.push(request.url);
      const response = isPage2(request.url) ? json([board(2)]) : json([board(1)], { headers: { ...next(2), ETag: '"p1"' } });
      Object.defineProperty(response, "url", { value: request.url });
      return response;
    }, { enableCache: true });
    await client.boards.listPage();
    sent.length = 0;

    const { emitted, error } = await collectPages(pagesOf(client));

    expect(error).toBeUndefined();
    expect(emitted).toEqual([
      { source: "cache", complete: false, ids: [["1"]] },
      { source: "network", complete: true, ids: [["1"], ["2"]] },
    ]);
    // The cache pass sent nothing; the network pass read both pages.
    expect(sent).toHaveLength(2);
  });

  it("with the ETag store: notModified when the store answered every page with a 304, false after a fresh one", async () => {
    let fresh = false;
    const client = onFetch(async (r) => {
      const etag = isPage2(r.url) ? '"p2"' : '"p1"';
      const response = !fresh && r.headers.get("If-None-Match") === etag
        ? new Response(null, { status: 304, headers: { ETag: etag } })
        : isPage2(r.url) ? json([board(2)], { headers: { ETag: etag } }) : json([board(1)], { headers: { ...next(2), ETag: etag } });
      Object.defineProperty(response, "url", { value: r.url });
      return response;
    }, { enableCache: true });
    await client.boards.list();
    const flags = async () => {
      const seen: Array<[string, boolean]> = [];
      for await (const e of pagesOf(client)) seen.push([e.source, e.notModified]);
      return seen;
    };
    expect(await flags()).toEqual([["cache", false], ["network", true]]);
    fresh = true;
    expect(await flags()).toEqual([["cache", false], ["network", false]]);
  });
});

describe("observePages' page cap (fizzy has no maxPages option; the client passes MAX_PAGES)", () => {
  const page = (id: string, next: string | null) => Object.freeze({ items: [{ id }], next, totalCount: null });

  it("stops a cache pass whose stored links cycle at the cap, and a network pass too, incomplete", async () => {
    const policies: unknown[] = [];
    const readPage = async (_continuation: string | undefined, o: RequestOptions) => {
      policies.push(o.values?.[CACHE_POLICY]);
      return page("1", `${BASE}/boards.json?page=2`);
    };
    const { emitted } = await collectPages(observePages(readPage, undefined, true, 3));
    expect(emitted).toEqual([
      { source: "cache", complete: false, ids: [["1"], ["1"], ["1"]] },
      { source: "network", complete: false, ids: [["1"], ["1"], ["1"]] },
    ]);
    expect(policies).toEqual(["cache-only", "cache-only", "cache-only", "network-only", "network-only", "network-only"]);
  });

  it("a walk that ends under the cap is complete", async () => {
    const readPage = async (continuation: string | undefined) => (continuation ? page("2", null) : page("1", "next"));
    const { emitted } = await collectPages(observePages(readPage, undefined, false, 2));
    expect(emitted).toEqual([{ source: "network", complete: true, ids: [["1"], ["2"]] }]);
  });
});

// ---------------------------------------------------------------------------
// Every GET of a pass is counted once, by the answer it finally got
// ---------------------------------------------------------------------------

/** A promise and the function that settles it. */
function gate<T = void>() {
  let open!: (value: T) => void;
  const opened = new Promise<T>((resolve) => { open = resolve; });
  return { opened, open };
}

const tick = () => new Promise((resolve) => setImmediate(resolve));

describe("observe counts every GET of a network pass", () => {
  const run = async <T>(stream: AsyncIterable<Observed<T>>) => {
    const out: Array<[string, boolean]> = [];
    for await (const e of stream) out.push([e.source, e.notModified]);
    return out;
  };

  it("a GET through a client with neither store nor executor counts, as no revalidation", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    // Another client, storeless, answering a changed board 2.
    const bare = onFetch(async () => json(board(2, "changed")));
    const read = async (o: RequestOptions) => [await c.boards.get(1, o), await bare.boards.get(2, o)];
    const network = (await run(c.observe(read))).filter(([source]) => source === "network");
    expect(network).toEqual([["network", false]]);
  });

  it("a cache-only store hit inside the network pass counts, as no revalidation", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json(board(2), { headers: { ETag: '"b"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await c.boards.get(2);
    // Board 2 is read from the store whatever the pass's policy: nothing
    // asked the origin about it, so the pass can't say it is unchanged.
    const read = async (o: RequestOptions) => [
      await c.boards.get(1, o),
      await c.boards.get(2, { ...o, values: { ...o.values, [CACHE_POLICY]: "cache-only" } }),
    ];
    const network = (await run(c.observe(read))).filter(([source]) => source === "network");
    expect(network).toEqual([["network", false]]);
  });

  it("a retry takes back its own pass's attempt only, never another pass's, even through a shared response", async () => {
    // One bodyless 503, handed to both passes by the transport.
    const busy = new Response(null, { status: 503, headers: { "Retry-After": "1" } });
    const aAnswered = gate();
    const aRetried = gate();
    const notModified = (etag: string) => new Response(null, { status: 304, headers: { ETag: etag } });

    // Pass A retries its busy GET of board 1 into a store 304: true.
    let aSends = 0;
    const a = onFetch(async (r) => {
      aSends++;
      if (aSends === 1) return json(board(1), { headers: { ETag: '"a"' } });
      if (aSends === 2) { aAnswered.open(); return busy; }
      aRetried.open();
      return notModified('"a"');
    }, { enableCache: true, enableRetry: true });
    await a.boards.get(1);

    // Pass B reads board 2 into a terminal 503 (no retry), recovers, then
    // revalidates board 1: one GET failed, so false.
    let bSends = 0;
    const b = onFetch(async () => {
      bSends++;
      if (bSends === 1) return json(board(1), { headers: { ETag: '"b"' } });
      if (bSends === 2) { await aAnswered.opened; await tick(); return busy; }
      await aRetried.opened;
      return notModified('"b"');
    }, { enableCache: true });
    await b.boards.get(1);
    const bRead = async (o: RequestOptions) => {
      const fallback = await b.boards.get(2, o).catch(() => board(2, "fallback"));
      return [fallback, await b.boards.get(1, o)];
    };

    const [ra, rb] = await Promise.all([run(a.observe(getBoard(a))), run(b.observe(bRead))]);
    expect(ra.at(-1)).toEqual(["network", true]);
    expect(rb.at(-1)).toEqual(["network", false]);
  });
});

describe("observe and observePages stop at the caller's cancellation", () => {
  /** A client whose cache pass runs (it has an executor); the reads below never reach it. */
  const c = onExecutor(async () => { throw new Error("not used"); });

  it("a cache read that succeeds after the caller aborted emits nothing, and no network pass starts", async () => {
    const controller = new AbortController();
    const held = gate();
    const policies: unknown[] = [];
    const stream = c.observe(async (o) => {
      policies.push(o.values?.[CACHE_POLICY]);
      await held.opened;
      return "value";
    }, { signal: controller.signal });
    const result = collect(stream);
    await tick();
    controller.abort();
    held.open();
    const { emissions, error } = await result;
    expect(emissions).toEqual([]);
    expect(error).toBe(controller.signal.reason);
    expect(policies).toEqual(["cache-only"]);
  });

  it("a network read that succeeds after the caller aborted is not emitted", async () => {
    const controller = new AbortController();
    const held = gate();
    const stream = c.observe(async (o) => {
      if (o.values?.[CACHE_POLICY] === "cache-only") return "cached";
      await held.opened;
      return "fresh";
    }, { signal: controller.signal });
    const iterator = stream[Symbol.asyncIterator]();
    expect((await iterator.next()).value?.source).toBe("cache");
    const pending = iterator.next();
    await tick();
    controller.abort();
    held.open();
    await expect(pending).rejects.toBe(controller.signal.reason);
  });

  it("observePages: a page that arrives after the caller aborted ends the walk, emitting nothing, reading no further page", async () => {
    for (const pass of ["cache-only", "network-only"]) {
      const controller = new AbortController();
      const held = gate();
      const reads: Array<[unknown, string | undefined]> = [];
      const stream = c.observePages<{ id: string }>(async (continuation, o) => {
        const policy = o.values?.[CACHE_POLICY];
        reads.push([policy, continuation]);
        if (policy !== pass) throw new CacheMissError();
        if (continuation === undefined) await held.opened;
        return { items: [{ id: continuation ?? "1" }], next: continuation === undefined ? "2" : null } as never;
      }, { signal: controller.signal });
      const result = collectPages(stream);
      while (!reads.some(([p]) => p === pass)) await tick();
      controller.abort();
      held.open();
      const { emitted, error } = await result;
      expect(emitted).toEqual([]);
      expect(error).toBe(controller.signal.reason);
      expect(reads.filter(([p]) => p === pass)).toEqual([[pass, undefined]]);
    }
  });
});

describe("overlapping next() calls run in order", () => {
  const c = onExecutor(async () => { throw new Error("not used"); });

  it("observe: a second pull waits for the cache pass, and the pulls yield cache then network", async () => {
    const held = gate();
    const calls: unknown[] = [];
    const iterator = c.observe(async (o) => {
      const policy = o.values?.[CACHE_POLICY];
      calls.push(policy);
      if (policy === "cache-only") { await held.opened; return "cached"; }
      return "fresh";
    })[Symbol.asyncIterator]();
    const first = iterator.next();
    const second = iterator.next();
    await tick();
    await tick();
    expect(calls).toEqual(["cache-only"]);
    held.open();
    expect((await first).value?.source).toBe("cache");
    expect((await second).value?.source).toBe("network");
    expect(calls).toEqual(["cache-only", "network-only"]);
  });

  it("observePages: the same", async () => {
    const held = gate();
    const calls: unknown[] = [];
    const iterator = c.observePages<{ id: string }>(async (_continuation, o) => {
      const policy = o.values?.[CACHE_POLICY];
      calls.push(policy);
      if (policy === "cache-only") await held.opened;
      return { items: [{ id: String(policy) }], next: null } as never;
    })[Symbol.asyncIterator]();
    const first = iterator.next();
    const second = iterator.next();
    await tick();
    await tick();
    expect(calls).toEqual(["cache-only"]);
    held.open();
    expect((await first).value?.source).toBe("cache");
    expect((await second).value?.source).toBe("network");
  });
});

describe("a finished network pass leaves no listener on its own signal", () => {
  it("after a 20-page executor walk, whose pass signal the read held on to", async () => {
    const handed = new Set<AbortSignal | undefined>();
    const client = onExecutor(async (r) => {
      if (r.requestOptions.values?.[CACHE_POLICY] === "cache-only") throw new CacheMissError();
      handed.add(r.signal);
      const page = Number(new URL(r.url).searchParams.get("page") ?? "1");
      return json([board(page)], { headers: page < 20 ? next(page + 1) : {} });
    });
    const signals = new Set<AbortSignal>();
    const stream = client.observePages((continuation, o) => {
      if (o.values?.[CACHE_POLICY] === "network-only") signals.add(o.signal!);
      return client.boards.listPage({ continuation }, o);
    });
    const { emitted } = await collectPages(stream);
    expect(emitted.at(-1)?.ids).toHaveLength(20);
    expect(signals.size).toBe(1);
    // Every execute of the pass was handed the pass's one untallied signal.
    expect(handed.size).toBe(1);
    const [passSignal] = [...signals];
    // One per execute was left before. What may remain is Node's own
    // follower for each Request built on the signal (how many varies by Node
    // version; they go when the Request is collected), told apart here by
    // their source, read off a Request built on a probe signal.
    const probe = new AbortController().signal;
    const built = new Request(BASE, { signal: probe });
    const nodeOwn = new Set(getEventListeners(probe, "abort").map(String));
    expect(built.signal).toBeDefined();
    expect(getEventListeners(passSignal!, "abort").filter((listener) => !nodeOwn.has(String(listener)))).toEqual([]);
  });
});

describe("the hooks read an executor's flag per call, not per response", () => {
  it("a marked 204 handed back for a GET and then for a DELETE: fromCache true, then false", async () => {
    const seen: Array<[string, boolean]> = [];
    const hooks: FizzyHooks = { onRequestEnd: (info, result) => { seen.push([info.method, result.fromCache]); } };
    const reused = markNotModified(new Response(null, { status: 204 }));
    const c = onExecutor(async () => reused, { hooks });
    await c.raw.GET("/boards/{boardId}.json" as never, { params: { path: { boardId: "1" } } } as never);
    await c.boards.delete("1");
    expect(seen).toEqual([["GET", true], ["DELETE", false]]);
  });
});


// ---------------------------------------------------------------------------
// A client.use() middleware's own answer counts (round-2 finding 1)
// ---------------------------------------------------------------------------

describe("observe counts a GET a client middleware answered, or whose answer it replaced, as no revalidation", () => {
  const networkOf = async <T>(stream: AsyncIterable<Observed<T>>) => {
    const out: Array<[string, boolean, T]> = [];
    for await (const e of stream) out.push([e.source, e.notModified, e.value]);
    return out.filter(([source]) => source === "network");
  };

  /** Answers every GET of board 2 itself, with a body that changes each time. */
  const answersBoard2 = () => {
    let n = 0;
    return {
      onRequest({ request }: { request: Request }) {
        return new URL(request.url).pathname.endsWith("/boards/2") ? json(board(2, `changed ${++n}`)) : undefined;
      },
    };
  };

  const read = (c: FizzyClient) => async (o: RequestOptions) => [await c.boards.get(1, o), await c.boards.get(2, o)];

  it("on the default stack, after the store revalidated the other GET", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    c.use(answersBoard2());
    const network = await networkOf(c.observe(read(c)));
    expect(network.map(([s, nm]) => [s, nm])).toEqual([["network", false]]);
    // The store did revalidate board 1: the false comes from board 2 alone.
    expect(t.seen).toHaveLength(2);
    expect(t.seen[1]!.headers["if-none-match"]).toBe('"a"');
  });

  it("the same read with the middleware letting board 2 through to a store 304 is notModified (control)", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json(board(2), { headers: { ETag: '"b"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
      new Response(null, { status: 304, headers: { ETag: '"b"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    await c.boards.get(2);
    c.use({ onRequest: () => undefined, onResponse: () => undefined });
    expect((await networkOf(c.observe(read(c)))).map(([s, nm]) => [s, nm])).toEqual([["network", true]]);
  });

  it("on an executor client, after the executor flagged the other GET", async () => {
    const t = cachingExecutor(() => markNotModified(json(board(1))));
    const c = onExecutor(t.executor);
    await c.boards.get(1, { values: { [CACHE_POLICY]: "network-only" } });
    c.use(answersBoard2());
    const network = await networkOf(c.observe(read(c)));
    expect(network.map(([s, nm]) => [s, nm])).toEqual([["network", false]]);
  });

  it("a middleware that replaces a store-revalidated answer on its way back", async () => {
    const t = scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    c.use({ onResponse: ({ response }) => (response.status === 200 ? json(board(1, "rewritten")) : undefined) });
    const network = await networkOf(c.observe(getBoard(c)));
    expect(network.map(([s, nm, v]) => [s, nm, v.name])).toEqual([["network", false, "rewritten"]]);
  });

  it("a middleware's answer under observePages counts too", async () => {
    const t = scripted([
      json([board(1)], { headers: { ETag: '"p1"', ...next(2) } }),
      json([board(2)], { headers: { ETag: '"p2"' } }),
      new Response(null, { status: 304, headers: { ETag: '"p1"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    const first = await c.boards.listPage();
    await c.boards.listPage({ continuation: first.next! });
    // Reads 1 and 2 are the cache pass's store hits; read 3 is the network
    // pass's page 1, a store 304; the middleware answers read 4, page 2.
    let reads = 0;
    c.use({ onRequest: () => (++reads === 4 ? json([board(2, "elsewhere")]) : undefined) });
    const out: Array<[string, boolean, number]> = [];
    for await (const e of c.observePages((continuation, o) => c.boards.listPage({ continuation }, o))) {
      out.push([e.source, e.notModified, e.pages.length]);
    }
    expect(out).toEqual([["cache", false, 2], ["network", false, 2]]);
    expect(t.seen).toHaveLength(3);
  });
  describe("a middleware that answers with a response handed back for another call", () => {
    /**
     * Answers board 2 itself: the cache pass's GET with a new response, the
     * network pass's with `saved`, the response an earlier call got.
     */
    const answersBoard2With = (saved: Response) => {
      let n = 0;
      return {
        onRequest({ request }: { request: Request }) {
          if (!/\/boards\/2(\.json)?$/.test(new URL(request.url).pathname)) return undefined;
          return ++n === 1 ? json(board(2, "cached")) : saved;
        },
      };
    };
    /** An earlier raw GET's response, its body left unread for the middleware to hand on. */
    const earlierRawGet = async (c: FizzyClient) =>
      (await c.raw.GET("/boards/{boardId}.json" as never, { params: { path: { boardId: "2" } }, parseAs: "stream" } as never) as { response: Response }).response;

    it("on the default stack: the changed value is no revalidation", async () => {
      const t = scripted([
        json(board(1), { headers: { ETag: '"a"' } }),
        json(board(2, "changed"), { headers: { ETag: '"b"' } }),
        new Response(null, { status: 304, headers: { ETag: '"a"' } }),
      ]);
      const c = onFetch(t.fetch, { enableCache: true });
      await c.boards.get(1);
      const saved = await earlierRawGet(c);
      c.use(answersBoard2With(saved));
      const network = await networkOf(c.observe(read(c)));
      expect(network.map(([s, nm, v]) => [s, nm, v[1]!.name])).toEqual([["network", false, "changed"]]);
      // The store did revalidate board 1: the false comes from board 2 alone.
      expect(t.seen).toHaveLength(3);
      expect(t.seen[2]!.headers["if-none-match"]).toBe('"a"');
    });

    it("on an executor client: the changed value is no revalidation", async () => {
      const t = cachingExecutor((request) =>
        /\/boards\/2(\.json)?$/.test(new URL(request.url).pathname) ? markNotModified(json(board(2, "changed"))) : markNotModified(json(board(1))));
      const c = onExecutor(t.executor);
      await c.boards.get(1, { values: { [CACHE_POLICY]: "network-only" } });
      const saved = await earlierRawGet(c);
      c.use(answersBoard2With(saved));
      const network = await networkOf(c.observe(read(c)));
      expect(network.map(([s, nm, v]) => [s, nm, v[1]!.name])).toEqual([["network", false, "changed"]]);
    });
  });

  describe("the verdict is each call's own, whatever request objects or options it carries", () => {
    const board2Changed = () => scripted([
      json(board(1), { headers: { ETag: '"a"' } }),
      json(board(2), { headers: { ETag: '"b"' } }),
      new Response(null, { status: 304, headers: { ETag: '"a"' } }),
      json(board(2, "changed"), { headers: { ETag: '"b2"' } }),
    ]);

    it("a raw GET in the read, carrying only the pass's signal", async () => {
      const t = board2Changed();
      const c = onFetch(t.fetch, { enableCache: true });
      await c.boards.get(1);
      await c.boards.get(2);
      const rawBoard2 = (signal?: AbortSignal) =>
        c.raw.GET("/boards/{boardId}.json" as never, { params: { path: { boardId: "2" } }, signal } as never) as Promise<{ data: { name: string } }>;
      let n = 0;
      const network: Array<[string, boolean, string]> = [];
      for await (const e of c.observe(async (o) => [await c.boards.get(1, o), (++n === 1 ? { data: { name: "skipped" } } : await rawBoard2(o.signal)).data])) {
        network.push([e.source, e.notModified, e.value[1]!.name]);
      }
      expect(network.filter(([s]) => s === "network")).toEqual([["network", false, "changed"]]);
      expect(t.seen.at(-1)!.url).toMatch(/\/boards\/2/);
    });

    it("a middleware that hands on one Request per URL, for two GETs of the same board", async () => {
      const t = scripted([
        json(board(1), { headers: { ETag: '"a"' } }),
        json(board(1, "changed"), { headers: { ETag: '"a2"' } }),
        new Response(null, { status: 304, headers: { ETag: '"a2"' } }),
      ]);
      const c = onFetch(t.fetch, { enableCache: true });
      await c.boards.get(1);
      // GETs 1 and 2 are the cache pass's; the network pass's second GET is
      // handed on as the very Request its first was.
      let gets = 0;
      let first: Request | undefined;
      c.use({ onRequest({ request }) {
        if (++gets === 3) first = request;
        return gets === 4 ? first : undefined;
      } });
      const pass = await networkOf(c.observe(async (o) => [await c.boards.get(1, o), await c.boards.get(1, o)]));
      expect(pass.map(([s, nm, v]) => [s, nm, v[0]!.name, v[1]!.name])).toEqual([["network", false, "changed", "changed"]]);
      expect(t.seen).toHaveLength(3);
      expect(t.seen[2]!.headers["if-none-match"]).toBe('"a2"');
    });

    it("a middleware that hands on a new Request for each GET", async () => {
      const t = scripted([
        json(board(1), { headers: { ETag: '"a"' } }),
        json(board(1, "changed"), { headers: { ETag: '"a2"' } }),
      ]);
      const c = onFetch(t.fetch, { enableCache: true });
      await c.boards.get(1);
      c.use({ onRequest: ({ request }) => new Request(request) });
      const pass = await networkOf(c.observe(getBoard(c)));
      expect(pass.map(([s, nm, v]) => [s, nm, v.name])).toEqual([["network", false, "changed"]]);
    });
  });
});

// ---------------------------------------------------------------------------
// The observe redraw sample (round-2 finding 2)
// ---------------------------------------------------------------------------

describe("the observe doc sample's redraw rule", () => {
  /** client.ts's @example for observe, verbatim but for render and storeShared. */
  const sample = async (client: FizzyClient, id: number, storeShared: boolean) => {
    const rendered: Array<[string, string]> = [];
    const render = (value: { name: string }, source: string) => rendered.push([source, value.name]);
    let renderedCache = false;
    for await (const { value, source, notModified } of client.observe((o) => client.boards.get(id, o))) {
      if (notModified && renderedCache && !storeShared) continue;
      render(value, source);
      renderedCache = source === "cache";
    }
    return rendered;
  };

  it("renders a flagged network value after a cache miss", async () => {
    // The executor's cache is empty, so the cache pass misses; its network answer comes flagged.
    const t = cachingExecutor(() => markNotModified(json(board(1))));
    expect(await sample(onExecutor(t.executor), 1, false)).toEqual([["network", "Board 1"]]);
  });

  it("skips the flagged redraw only after rendering the cache emission", async () => {
    const t = cachingExecutor(() => markNotModified(json(board(1))));
    const c = onExecutor(t.executor);
    await c.boards.get(1, { values: { [CACHE_POLICY]: "network-only" } });
    expect(await sample(c, 1, false)).toEqual([["cache", "Board 1"]]);
    expect(await sample(c, 1, true)).toEqual([["cache", "Board 1"], ["network", "Board 1"]]);
  });

  it("a store another read refreshed between the passes: the flagged network value differs from the cache emission", async () => {
    // Why the rule needs storeShared: the network GET revalidates what is
    // stored when it is sent, which a concurrent read changed from A to B.
    const t = scripted([
      json(board(1, "A"), { headers: { ETag: '"a"' } }),
      json(board(1, "B"), { headers: { ETag: '"b"' } }),
      new Response(null, { status: 304, headers: { ETag: '"b"' } }),
    ]);
    const c = onFetch(t.fetch, { enableCache: true });
    await c.boards.get(1);
    const out: Array<[string, boolean, string]> = [];
    for await (const e of c.observe(getBoard(c))) {
      out.push([e.source, e.notModified, e.value.name]);
      // Another reader refreshes the store before the network pass starts.
      if (e.source === "cache") await c.boards.get(1, { values: { [CACHE_POLICY]: "network-only" } });
    }
    expect(out).toEqual([["cache", false, "A"], ["network", true, "B"]]);
  });
});
