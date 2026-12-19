/**
 * The request executor seam (basecamp-sdk SPEC §13 "Request Executor"): what
 * a client hands an app executor, what it makes of the answer, and the
 * default executor called directly.
 */
import { describe, it, expect, beforeAll, afterAll, afterEach } from "vitest";
import { setupServer } from "msw/node";
import { http, HttpResponse, delay } from "msw";
import {
  createFizzyClient,
  defaultExecutor,
  requestOptionsFor,
  retryPolicyFor,
  CacheMissError,
  FizzyError,
  TimeoutError,
  type ExecutorRequest,
  type RequestExecutor,
  type RequestInfo,
  type RequestResult,
} from "../src/index.js";
import { BoardsService } from "../src/generated/services/boards.js";
import { setFlagsFromString } from "node:v8";
import { runInNewContext } from "node:vm";
import { getEventListeners } from "node:events";
import { eitherAborts } from "../src/request-options.js";

// A full collection on demand: cancellation tests collect garbage mid-send.
setFlagsFromString("--expose-gc");
const gc = runInNewContext("gc") as () => void;
async function collectGarbage(): Promise<void> {
  for (let i = 0; i < 3; i++) {
    gc();
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
}

const ORIGIN = "https://fizzy.example.test";
const BASE_URL = `${ORIGIN}/999`;
const KEY = Symbol("app-key");
const board = (id: number) => ({
  id: String(id), name: `Board ${id}`, all_access: true, created_at: "2026-01-01T00:00:00Z", url: `${BASE_URL}/boards/${id}`,
});
const json = (body: unknown, init: ResponseInit = {}) =>
  new Response(JSON.stringify(body), { ...init, headers: { "Content-Type": "application/json", ...(init.headers ?? {}) } });

// MSW patches Headers to record raw header writes, and a copy of a Headers
// that had a name set twice then carries both values; real fetch stacks do
// not. So the client-side tests below run with no interceptor, against fake
// executors, and only the default executor's tests listen.
const server = setupServer();

async function rejection(promise: Promise<unknown>): Promise<unknown> {
  return promise.then(() => { throw new Error("expected a rejection"); }, (e: unknown) => e);
}

/** An executor that records each request and answers with `answer`. */
function recording(answer: (r: ExecutorRequest, n: number) => Response | Promise<Response> = () => json(board(1))) {
  const seen: ExecutorRequest[] = [];
  const executor: RequestExecutor = async (r) => { seen.push(r); return answer(r, seen.length); };
  return { seen, executor };
}

describe("constructing a client with an executor", () => {
  it("refuses a non-function, a fetch alongside it, and enableCache alongside it, as usage", () => {
    const fetch = (r: Request) => globalThis.fetch(r);
    for (const options of [
      { executor: "nope" as never },
      { executor: recording().executor, fetch },
      { executor: recording().executor, enableCache: true },
    ]) {
      let error: unknown;
      try { createFizzyClient({ baseUrl: BASE_URL, ...options }); } catch (e) { error = e; }
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("usage");
    }
  });

  it("needs no credential: the executor authenticates", () => {
    expect(() => createFizzyClient({ baseUrl: BASE_URL, executor: recording().executor })).not.toThrow();
  });
});

describe("what a client hands its executor", () => {
  it("a mutation: operation, method, URL, descriptive and caller headers without any credential or bookkeeping, body bytes, idempotency, policy, options, signal", async () => {
    const { seen, executor } = recording(() => json(board(3), { status: 201 }));
    const starts: string[] = [];
    const client = createFizzyClient({
      baseUrl: BASE_URL, accessToken: "secret-token", executor,
      hooks: { onRequestStart: (info) => { starts.push(info.url); } },
    });
    const controller = new AbortController();
    const options = { headers: { "X-Tag": "t" }, values: { [KEY]: "v" }, signal: controller.signal };
    await client.boards.create({ name: "New" }, options);

    expect(seen).toHaveLength(1);
    const r = seen[0]!;
    expect(r.operation).toMatchObject({ operation: "CreateBoard", isMutation: true });
    expect(r.method).toBe("POST");
    expect(r.url).toBe(`${BASE_URL}/boards.json`);
    expect(Object.fromEntries(r.headers)).toEqual({
      accept: "application/json",
      "content-type": "application/json",
      "user-agent": expect.stringContaining("fizzy-sdk-ts/"),
      "x-tag": "t",
      // A create carries a minted key (basecamp-sdk SPEC §13 "Idempotency Keys").
      "idempotency-key": expect.stringMatching(/^"[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"$/),
    });
    expect(r.body?.contentType).toBe("application/json");
    expect(JSON.parse(new TextDecoder().decode(r.body!.source as Uint8Array))).toMatchObject({ name: "New" });
    expect(r.body?.length).toBe((r.body!.source as Uint8Array).byteLength);
    expect(r.idempotent).toBe(false);
    expect(r.retryPolicy.maxAttempts).toBe(1);
    expect(r.requestOptions.values?.[KEY]).toBe("v");
    expect(r.requestOptions).not.toBe(options);
    expect(Object.isFrozen(r.requestOptions)).toBe(true);
    expect(r.signal).toBe(controller.signal);
    expect(starts).toHaveLength(1);
  });

  it("a read: idempotent, with its operation's retry policy; single-attempt when the client disables retry", async () => {
    const a = recording();
    await createFizzyClient({ baseUrl: BASE_URL, executor: a.executor }).boards.get("1");
    expect(a.seen[0]!.idempotent).toBe(true);
    expect(a.seen[0]!.body).toBeNull();
    expect(a.seen[0]!.retryPolicy).toEqual(retryPolicyFor("GetBoard", true));
    expect(a.seen[0]!.retryPolicy.maxAttempts).toBe(3);
    expect(a.seen[0]!.requestOptions).toEqual({});

    const b = recording();
    await createFizzyClient({ baseUrl: BASE_URL, executor: b.executor, enableRetry: false }).boards.get("1");
    expect(b.seen[0]!.retryPolicy.maxAttempts).toBe(1);
  });

  it("sends once and fires the request hooks once, whatever comes back", async () => {
    const { seen, executor } = recording(() => json({ error: "busy" }, { status: 503, headers: { "Retry-After": "0" } }));
    const events: string[] = [];
    const client = createFizzyClient({
      baseUrl: BASE_URL, executor,
      hooks: {
        onRequestStart: () => { events.push("start"); },
        onRequestEnd: (_i, result) => { events.push(`end ${result.statusCode}`); },
        onRetry: () => { events.push("retry"); },
      },
    });
    const error = await rejection(client.boards.get("1"));
    expect((error as FizzyError).httpStatus).toBe(503);
    expect(seen).toHaveLength(1);
    expect(events).toEqual(["start", "end 503"]);
  });

  it("every page of a walk, with its operation and the call's options", async () => {
    const { seen, executor } = recording((_r, n) =>
      n === 1
        ? json([board(1)], { headers: { Link: `<${BASE_URL}/boards.json?page=2>; rel="next"` } })
        : json([board(2)]));
    const client = createFizzyClient({ baseUrl: BASE_URL, executor });
    const boards = await client.boards.list(undefined, { headers: { "X-Tag": "w" }, values: { [KEY]: "w" } });
    expect(boards.map((b) => b.id)).toEqual(["1", "2"]);
    expect(seen.map((r) => r.operation.operation)).toEqual(["ListBoards", "ListBoards"]);
    expect(seen.map((r) => r.headers.get("X-Tag"))).toEqual(["w", "w"]);
    expect(seen.map((r) => r.requestOptions.values?.[KEY])).toEqual(["w", "w"]);
    expect(seen[1]!.url).toBe(`${BASE_URL}/boards.json?page=2`);
  });

  it("resolves a relative next link against the URL the executor answered from, refusing it off the API origin", async () => {
    const answeredFrom = (url: string, body: unknown, link: string) => {
      const response = json(body, { headers: { Link: link } });
      Object.defineProperty(response, "url", { value: url });
      return response;
    };
    // Redirected inside the executor to another origin: its relative next link is there too.
    const off = recording((_r, n) =>
      n === 1 ? answeredFrom("https://elsewhere.test/999/boards.json", [board(1)], '</999/boards.json?page=2>; rel="next"') : json([board(2)]));
    // A walk stops there, truncated, as the default stack's does; a page read refuses it.
    const walk = await createFizzyClient({ baseUrl: BASE_URL, executor: off.executor }).boards.list();
    expect(walk.map((b) => b.id)).toEqual(["1"]);
    expect(walk.meta.truncated).toBe(true);
    expect(off.seen).toHaveLength(1);
    const offPage = recording(() =>
      answeredFrom("https://elsewhere.test/999/boards.json", [board(1)], '</999/boards.json?page=2>; rel="next"'));
    const page = await rejection(createFizzyClient({ baseUrl: BASE_URL, executor: offPage.executor }).boards.listPage());
    expect(String((page as Error).message)).toMatch(/different origin/);

    // On the API origin, under another path: the relative link resolves against it.
    const on = recording((_r, n) =>
      n === 1 ? answeredFrom(`${BASE_URL}/moved/boards.json`, [board(1)], '<page2.json>; rel="next"') : json([board(2)]));
    await createFizzyClient({ baseUrl: BASE_URL, executor: on.executor }).boards.list();
    expect(on.seen[1]!.url).toBe(`${BASE_URL}/moved/page2.json`);
  });

  it("a page read and the read of its continuation", async () => {
    const { seen, executor } = recording((_r, n) =>
      n === 1 ? json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } }) : json([board(2)]));
    const client = createFizzyClient({ baseUrl: BASE_URL, executor });
    const first = await client.boards.listPage(undefined, { values: { [KEY]: "p" } });
    const second = await client.boards.listPage({ continuation: first.next! }, { values: { [KEY]: "p" } });
    expect(second.items.map((b) => b.id)).toEqual(["2"]);
    expect(seen.map((r) => r.operation.operation)).toEqual(["ListBoards", "ListBoards"]);
    expect(seen.map((r) => r.requestOptions.values?.[KEY])).toEqual(["p", "p"]);
  });

  it("the same whole operation record on a continuation read and on every page of a walk as on the first", async () => {
    const listBoards = { service: "Boards", operation: "ListBoards", resourceType: "boards", isMutation: false };

    const pages = recording((_r, n) =>
      n === 1 ? json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } }) : json([board(2)]));
    const pageClient = createFizzyClient({ baseUrl: BASE_URL, executor: pages.executor });
    const first = await pageClient.boards.listPage();
    await pageClient.boards.listPage({ continuation: first.next! });
    expect(pages.seen).toHaveLength(2);
    expect(pages.seen[0]!.operation).toStrictEqual(listBoards);
    expect(pages.seen[1]!.operation).toStrictEqual(pages.seen[0]!.operation);

    const walk = recording((_r, n) =>
      n < 3 ? json([board(n)], { headers: { Link: `<${BASE_URL}/boards.json?page=${n + 1}>; rel="next"` } }) : json([board(n)]));
    const boards = await createFizzyClient({ baseUrl: BASE_URL, executor: walk.executor }).boards.list();
    expect(boards.map((b) => b.id)).toEqual(["1", "2", "3"]);
    expect(walk.seen).toHaveLength(3);
    expect(walk.seen[0]!.operation).toStrictEqual(listBoards);
    expect(walk.seen[1]!.operation).toStrictEqual(walk.seen[0]!.operation);
    expect(walk.seen[2]!.operation).toStrictEqual(walk.seen[0]!.operation);
  });

  it("refuses configure as usage before the executor runs", async () => {
    const { seen, executor } = recording();
    const client = createFizzyClient({ baseUrl: BASE_URL, executor });
    const error = await rejection(client.boards.get("1", { configure: () => {} }));
    expect((error as FizzyError).code).toBe("usage");
    expect(seen).toHaveLength(0);
  });

  it("refuses caller headers on a request a client middleware moved off the API origin, before the executor runs", async () => {
    const { seen, executor } = recording();
    const client = createFizzyClient({ baseUrl: BASE_URL, executor });
    client.use({ onRequest: ({ request }) => new Request(request.url.replace(ORIGIN, "https://evil.example.test"), request) });
    const error = await rejection(client.boards.get("1", { headers: { "X-Tag": "secret" } }));
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
    expect(seen).toHaveLength(0);
  });

  it("refuses an invalid caller header as usage before the executor runs", async () => {
    const { seen, executor } = recording();
    const client = createFizzyClient({ baseUrl: BASE_URL, executor });
    const error = await rejection(client.boards.get("1", { headers: { Cookie: "session_token=x" } }));
    expect((error as FizzyError).code).toBe("usage");
    expect(seen).toHaveLength(0);
  });
});

describe("what a client makes of its executor's answer", () => {
  const clientAnswering = (executor: RequestExecutor) => createFizzyClient({ baseUrl: BASE_URL, executor });

  it("maps statuses as the default stack does, and a 504 to only-if-cached as cache_miss", async () => {
    const client = clientAnswering(async () => json({ error: "gateway" }, { status: 504 }));
    const miss = await rejection(client.boards.get("1", { headers: { "Cache-Control": "only-if-cached" } }));
    expect(miss).toBeInstanceOf(FizzyError);
    expect((miss as FizzyError).code).toBe("cache_miss");
    expect((miss as FizzyError).httpStatus).toBe(504);
    expect((miss as FizzyError).retryable).toBe(false);
    expect((miss as FizzyError).exitCode).toBe(11);
    const gateway = await rejection(client.boards.get("1", { headers: { "Cache-Control": "no-cache" } }));
    expect((gateway as FizzyError).code).toBe("api_error");
    expect((gateway as FizzyError).retryable).toBe(true);
  });

  it("refuses a status outside 200..599 as usage, and a non-Response as network", async () => {
    const interim = await rejection(clientAnswering(async () => {
      const response = new Response(null, { status: 200 });
      Object.defineProperty(response, "status", { value: 103 });
      return response;
    }).boards.get("1"));
    expect((interim as FizzyError).code).toBe("usage");
    expect((interim as FizzyError).message).toContain("103");
    const notAResponse = await rejection(clientAnswering(async () => ({ status: 200 }) as never).boards.get("1"));
    expect((notAResponse as FizzyError).code).toBe("network");
  });

  it("passes an error of the app's own through as the same instance, a thrown non-Error value too", async () => {
    class AppError extends Error {}
    const thrown = new AppError("app");
    expect(await rejection(clientAnswering(async () => { throw thrown; }).boards.get("1"))).toBe(thrown);
    const value = { reason: "not an Error" };
    expect(await rejection(clientAnswering(async () => { throw value; }).boards.get("1"))).toBe(value);
    const sdkError = new FizzyError("forbidden", "no");
    expect(await rejection(clientAnswering(async () => { throw sdkError; }).boards.get("1"))).toBe(sdkError);
  });

  it("maps CacheMissError to cache_miss and TimeoutError (or a DOMException named TimeoutError) to a retryable network error", async () => {
    const missed = new CacheMissError();
    const miss = await rejection(clientAnswering(async () => { throw missed; }).boards.get("1"));
    expect((miss as FizzyError).code).toBe("cache_miss");
    expect((miss as FizzyError).retryable).toBe(false);
    expect((miss as FizzyError).cause).toBe(missed);
    for (const timedOut of [new TimeoutError(), new DOMException("slow", "TimeoutError")]) {
      const error = await rejection(clientAnswering(async () => { throw timedOut; }).boards.get("1"));
      expect((error as FizzyError).code).toBe("network");
      expect((error as FizzyError).retryable).toBe(true);
    }
  });

  it("lets a cancellation through unwrapped, even one shaped like an outcome", async () => {
    const controller = new AbortController();
    controller.abort();
    const timedOut = new TimeoutError();
    const error = await rejection(
      clientAnswering(async () => { throw timedOut; }).boards.get("1", { signal: controller.signal }),
    );
    expect(error).toBe(timedOut);
  });

  it("reports an executor's throw to onRequestEnd", async () => {
    const thrown = new Error("app");
    const ends: unknown[] = [];
    const client = createFizzyClient({
      baseUrl: BASE_URL, executor: async () => { throw thrown; },
      hooks: { onRequestEnd: (_i, result) => { ends.push(result.error); } },
    });
    await rejection(client.boards.get("1"));
    expect(ends).toEqual([thrown]);
  });

  it("hands the hooks a thrown non-Error value as an Error carrying it as cause, and the caller the value", async () => {
    for (const value of [Object.create(null), "plain", 42]) {
      const ends: unknown[] = [];
      const client = createFizzyClient({
        baseUrl: BASE_URL, executor: async () => { throw value; },
        hooks: { onRequestEnd: (_i, result) => { ends.push(result.error); } },
      });
      expect(await rejection(client.boards.get("1"))).toBe(value);
      expect(ends).toHaveLength(1);
      expect(ends[0]).toBeInstanceOf(Error);
      expect((ends[0] as Error).cause).toBe(value);
    }
  });
});

describe("a caller's own request ids under an executor", () => {
  it("reach the executor, hooks or not, where the SDK's bookkeeping id does not", async () => {
    for (const hooks of [undefined, { onRequestStart: () => {} }]) {
      const { seen, executor } = recording();
      const client = createFizzyClient({ baseUrl: BASE_URL, executor, hooks });
      await client.boards.get("1", { headers: { "X-Request-Id": "trace-1", "X-SDK-Request-Id": "mine" } });
      await client.boards.get("1");
      expect(seen[0]!.headers.get("X-Request-Id")).toBe("trace-1");
      expect(seen[0]!.headers.get("X-SDK-Request-Id")).toBe("mine");
      expect(seen[1]!.headers.has("X-Request-Id")).toBe(false);
      expect(seen[1]!.headers.has("X-SDK-Request-Id")).toBe(false);
    }
  });
});

/** A hand-built request, as an app calling the default executor directly would build it. */
function hand(init: Partial<ExecutorRequest> & { url: string }): ExecutorRequest {
  return {
    operation: { service: "Board", operation: "GetBoard", resourceType: "board", isMutation: false },
    method: "GET",
    headers: new Headers({ Accept: "application/json", "User-Agent": "app" }),
    body: null,
    idempotent: true,
    retryPolicy: retryPolicyFor("GetBoard", true),
    requestOptions: {},
    signal: undefined,
    ...init,
  };
}

describe("defaultExecutor", () => {
  beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
  afterEach(() => server.resetHandlers());
  afterAll(() => server.close());

  it("is constructed with exactly one credential, over HTTPS unless on localhost", () => {
    for (const options of [{}, { accessToken: "a", auth: { authenticate: async () => {} } }, { accessToken: "a", baseUrl: "http://fizzy.example.test" }]) {
      let error: unknown;
      try { defaultExecutor(options); } catch (e) { error = e; }
      expect((error as FizzyError).code).toBe("usage");
    }
  });

  it("authenticates every attempt and retries an idempotent read on its operation's statuses", async () => {
    const auths: (string | null)[] = [];
    let n = 0;
    server.use(http.get(`${BASE_URL}/boards/1`, ({ request }) => {
      auths.push(request.headers.get("Authorization"));
      return ++n < 3 ? HttpResponse.json({}, { status: 429, headers: { "Retry-After": "0" } }) : HttpResponse.json(board(1));
    }));
    const tokens = ["one", "two", "three"];
    const execute = defaultExecutor({ accessToken: async () => tokens.shift()!, baseUrl: BASE_URL });
    const response = await execute(hand({ url: `${BASE_URL}/boards/1` }));
    expect(response.status).toBe(200);
    expect(auths).toEqual(["Bearer one", "Bearer two", "Bearer three"]);
  });

  it("sends a non-idempotent request once", async () => {
    let n = 0;
    server.use(http.post(`${BASE_URL}/boards.json`, () => { n++; return HttpResponse.json({}, { status: 503 }); }));
    const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL });
    const response = await execute(hand({ url: `${BASE_URL}/boards.json`, method: "POST", idempotent: false, retryPolicy: retryPolicyFor("CreateBoard", false) }));
    expect(response.status).toBe(503);
    expect(n).toBe(1);
  });

  it("never resends an only-if-cached 504, even under a policy that retries 504; does resend a plain 504 under it", async () => {
    let n = 0;
    server.use(http.get(`${BASE_URL}/boards/1`, () => { n++; return HttpResponse.json({}, { status: 504 }); }));
    const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL });
    const policy = { maxAttempts: 3, retryOn: [504], baseDelayMs: 0, backoff: "constant" as const };
    const cached = await execute(hand({
      url: `${BASE_URL}/boards/1`,
      headers: new Headers({ Accept: "application/json", "Cache-Control": "only-if-cached" }),
      retryPolicy: policy,
    }));
    expect(cached.status).toBe(504);
    expect(n).toBe(1);
    n = 0;
    await execute(hand({ url: `${BASE_URL}/boards/1`, retryPolicy: policy }));
    expect(n).toBe(3);
  });

  it("never resends a write's redirect, even under a policy that lists its status", async () => {
    const policy = { maxAttempts: 3, retryOn: [302, 307, 503], baseDelayMs: 0, backoff: "constant" as const };
    for (const [method, status] of [["PATCH", 302], ["PUT", 307], ["DELETE", 302], ["POST", 307]] as const) {
      let n = 0;
      let landed = 0;
      server.use(
        http.all(`${BASE_URL}/boards/1`, () => { n++; return new HttpResponse(null, { status, headers: { Location: `${BASE_URL}/boards/landed` } }); }),
        http.all(`${BASE_URL}/boards/landed`, () => { landed++; return HttpResponse.json(board(1)); }),
      );
      const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL });
      // TypeScript's default executor throws the write's redirect as the
      // SDK's api_error, so no retry decision ever sees it.
      const error = await execute(hand({ url: `${BASE_URL}/boards/1`, method, idempotent: true, retryPolicy: policy })).catch((e: unknown) => e);
      expect([method, (error as FizzyError).code, (error as FizzyError).httpStatus, n, landed]).toEqual([method, "api_error", status, 1, 0]);
    }
  });

  it("never resends a write's redirect that carries no Location, even under a policy that lists its status", async () => {
    const policy = { maxAttempts: 3, retryOn: [302, 307, 503], baseDelayMs: 0, backoff: "constant" as const };
    for (const [method, status] of [["PUT", 307], ["PATCH", 302], ["DELETE", 307], ["POST", 302]] as const) {
      let n = 0;
      server.use(http.all(`${BASE_URL}/boards/1`, () => { n++; return new HttpResponse(null, { status, headers: { "X-Request-Id": "req-bare" } }); }));
      const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL });
      const error = await execute(hand({ url: `${BASE_URL}/boards/1`, method, idempotent: true, retryPolicy: policy })).catch((e: unknown) => e);
      expect(error, method).toBeInstanceOf(FizzyError);
      const e = error as FizzyError;
      expect([method, e.code, e.httpStatus, e.requestId, e.retryable, n]).toEqual([method, "api_error", status, "req-bare", false, 1]);
    }
  });

  it("refuses a request off its origin before the auth strategy runs, naming only the origin", async () => {
    let authenticated = 0;
    const execute = defaultExecutor({ auth: { authenticate: async () => { authenticated++; } }, baseUrl: BASE_URL });
    const error = await rejection(execute(hand({ url: "https://evil.example.test/steal?sig=secret" })));
    expect((error as FizzyError).code).toBe("usage");
    expect((error as FizzyError).message).toContain("https://evil.example.test");
    expect((error as FizzyError).message).not.toContain("sig=secret");
    expect(authenticated).toBe(0);
  });

  it("rejects with TimeoutError past its budget; a client on it reports a retryable network error", async () => {
    server.use(http.get(`${BASE_URL}/boards/1`, async () => { await delay(2000); return HttpResponse.json(board(1)); }));
    const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, requestTimeoutMs: 50 });
    expect(await rejection(execute(hand({ url: `${BASE_URL}/boards/1` })))).toBeInstanceOf(TimeoutError);
    const error = await rejection(createFizzyClient({ baseUrl: BASE_URL, executor: execute }).boards.get("1"));
    expect((error as FizzyError).code).toBe("network");
    expect((error as FizzyError).retryable).toBe(true);
  });

  it("passes what the auth strategy throws through as the app's own; a failure to send is network, its kind kept and its text withheld", async () => {
    const thrown = new Error("token service down");
    const failing = defaultExecutor({ auth: { authenticate: async () => { throw thrown; } }, baseUrl: BASE_URL });
    expect(await rejection(failing(hand({ url: `${BASE_URL}/boards/1` })))).toBe(thrown);

    const broken = new TypeError("socket hang up");
    const unsent = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch: async () => { throw broken; } });
    const error = await rejection(unsent(hand({ url: `${BASE_URL}/boards/1` })));
    expect((error as FizzyError).code).toBe("network");
    expect((error as FizzyError).cause).not.toBe(broken);
    expect((error as FizzyError).cause?.name).toBe("TypeError");
    expect((error as FizzyError).message).not.toContain("socket hang up");
  });

  it("applies the call's configure and hands its transport the request bound to the call's options", async () => {
    const sent: { tag: string | null; value: unknown; auth: string | null }[] = [];
    const execute = defaultExecutor({
      accessToken: "t", baseUrl: BASE_URL,
      fetch: async (request) => {
        sent.push({ tag: request.headers.get("X-Configured"), value: requestOptionsFor(request)?.values?.[KEY], auth: request.headers.get("Authorization") });
        return json(board(1));
      },
    });
    await execute(hand({
      url: `${BASE_URL}/boards/1`,
      requestOptions: { values: { [KEY]: "bound" }, configure: (r) => { r.headers.set("X-Configured", "yes"); } },
    }));
    expect(sent).toEqual([{ tag: "yes", value: "bound", auth: "Bearer t" }]);
  });

  describe("a configure that returns a freshly built Request", () => {
    /**
     * Records each request, collects garbage, calls `sent`, then answers 200
     * after 300 ms unless the request it was handed aborts first.
     */
    function slowTransport(sent?: () => void) {
      const seen: Request[] = [];
      const fetch = async (request: Request) => {
        seen.push(request);
        await collectGarbage();
        sent?.();
        return new Promise<Response>((resolve, reject) => {
          if (request.signal.aborted) return reject(request.signal.reason);
          const timer = setTimeout(() => resolve(json(board(1))), 300);
          request.signal.addEventListener("abort", () => {
            clearTimeout(timer);
            reject(request.signal.reason);
          }, { once: true });
        });
      };
      return { seen, fetch };
    }
    // Same origin and method, another path, the headers copied: no signal.
    const fresh = (request: Request) => new Request(`${BASE_URL}/boards/2`, { headers: request.headers });

    it("is still cancelled by the call's signal", async () => {
      const controller = new AbortController();
      const t = slowTransport(() => controller.abort(new Error("cancelled")));
      const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });

      const error = await rejection(execute(hand({
        url: `${BASE_URL}/boards/1`,
        signal: controller.signal,
        requestOptions: { signal: controller.signal, configure: fresh },
      })));
      expect(error).toEqual(new Error("cancelled"));
      expect(t.seen.map((r) => r.url)).toEqual([`${BASE_URL}/boards/2`]);
      expect(t.seen[0]!.signal.aborted).toBe(true);
    });

    it("is still cancelled by the executor's timeout, as TimeoutError", async () => {
      const t = slowTransport();
      const execute = defaultExecutor({
        accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false, requestTimeoutMs: 30,
      });

      expect(await rejection(execute(hand({ url: `${BASE_URL}/boards/1`, requestOptions: { configure: fresh } }))))
        .toBeInstanceOf(TimeoutError);
      expect(t.seen.map((r) => r.url)).toEqual([`${BASE_URL}/boards/2`]);
      expect(t.seen[0]!.signal.aborted).toBe(true);
    });
  });

  it("a client on it sends what the default stack sends, and the request hooks fire once per execute", async () => {
    const seen: { auth: string | null; tag: string | null }[] = [];
    let n = 0;
    server.use(http.get(`${BASE_URL}/boards/1`, ({ request }) => {
      seen.push({ auth: request.headers.get("Authorization"), tag: request.headers.get("X-Tag") });
      return ++n < 2 ? HttpResponse.json({}, { status: 503 }) : HttpResponse.json(board(1));
    }));
    const starts: number[] = [];
    const client = createFizzyClient({
      baseUrl: BASE_URL,
      executor: defaultExecutor({ accessToken: "t", baseUrl: BASE_URL }),
      hooks: { onRequestStart: (info) => { starts.push(info.attempt); } },
    });
    expect((await client.boards.get("1", { headers: { "X-Tag": "x" } })).id).toBe("1");
    expect(seen).toEqual([{ auth: "Bearer t", tag: "x" }, { auth: "Bearer t", tag: "x" }]);
    expect(starts).toEqual([1]);
  }, 10_000);
});

describe("a service constructed directly over an executor client's raw", () => {
  it("hands every page of a walk to the executor with the call's headers, values and operation", async () => {
    const { seen, executor } = recording((_r, n) => n === 1
      ? json([board(1)], { headers: { Link: `<${BASE_URL}/boards.json?page=2>; rel="next"` } })
      : json([board(2)]));
    const client = createFizzyClient({ baseUrl: BASE_URL, executor });
    const direct = new BoardsService(client.raw);

    const boards = await direct.list(undefined, { headers: { "X-Caller": "c" }, values: { [KEY]: "v" } });

    expect(boards.map((b) => b.id)).toEqual(["1", "2"]);
    expect(seen.map((r) => r.url)).toEqual([`${BASE_URL}/boards.json`, `${BASE_URL}/boards.json?page=2`]);
    for (const request of seen) {
      expect(request.headers.get("X-Caller")).toBe("c");
      expect(request.requestOptions.values?.[KEY]).toBe("v");
      expect(request.operation.operation).toBe("ListBoards");
    }
  });
});

describe("a walk over responses with no url, under an executor", () => {
  // Response.json() has an empty url: a relative next link resolves against
  // the URL the SDK handed the executor for that page.
  const pages = () => [
    () => Response.json([board(1)], { headers: { Link: '<?page=2>; rel="next"' } }),
    () => Response.json([board(2)], { headers: { Link: '<boards.json?page=3>; rel="next"' } }),
    () => Response.json([board(3)]),
  ];
  const expectedUrls = [`${BASE_URL}/boards.json`, `${BASE_URL}/boards.json?page=2`, `${BASE_URL}/boards.json?page=3`];
  const services: Array<[string, (client: ReturnType<typeof createFizzyClient>) => BoardsService]> = [
    ["the client's service", (client) => client.boards],
    ["a service constructed over client.raw", (client) => new BoardsService(client.raw)],
  ];
  for (const [label, serviceOf] of services) {
    it(`an app executor's: every page, with the call's options (${label})`, async () => {
      const answers = pages();
      const { seen, executor } = recording((_r, n) => {
        const response = answers[n - 1]!();
        expect(response.url).toBe("");
        return response;
      });
      const client = createFizzyClient({ baseUrl: BASE_URL, executor });
      const boards = await serviceOf(client).list(undefined, { headers: { "X-Tag": "a" }, values: { [KEY]: "v" } });
      expect(boards.map((b) => b.id)).toEqual(["1", "2", "3"]);
      expect(boards.meta.truncated).toBe(false);
      expect(seen.map((r) => r.url)).toEqual(expectedUrls);
      for (const request of seen) {
        expect(request.headers.get("X-Tag")).toBe("a");
        expect(request.requestOptions).toBe(seen[0]!.requestOptions);
      }
    });

    it(`the default executor's, over a fetch that builds its responses (${label})`, async () => {
      const answers = pages();
      const sent: Request[] = [];
      const fetch = async (request: Request) => {
        sent.push(request);
        const response = answers[sent.length - 1]!();
        expect(response.url).toBe("");
        return response;
      };
      const client = createFizzyClient({
        baseUrl: BASE_URL,
        executor: defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch }),
      });
      const boards = await serviceOf(client).list(undefined, { headers: { "X-Tag": "a" }, values: { [KEY]: "v" } });
      expect(boards.map((b) => b.id)).toEqual(["1", "2", "3"]);
      expect(sent.map((r) => r.url)).toEqual(expectedUrls);
      for (const request of sent) {
        expect(request.headers.get("X-Tag")).toBe("a");
        expect(requestOptionsFor(request)?.values?.[KEY]).toBe("v");
      }
    });
  }
});

describe("a caller header named __proto__, under an executor", () => {
  it("reaches the executor, in its headers and its options' snapshot", async () => {
    const { seen, executor } = recording();
    const client = createFizzyClient({ baseUrl: BASE_URL, executor });
    const headers = JSON.parse('{"__proto__":"x"}') as Record<string, string>;
    await client.boards.get("1", { headers });
    expect(seen[0]!.headers.get("__proto__")).toBe("x");
    expect(Object.entries(seen[0]!.requestOptions.headers ?? {})).toEqual([["__proto__", "x"]]);
  });
});

describe("configure on a redirected request, under the default executor", () => {
  it("runs again on each hop, built from the executor's request, so the hop carries its own URL's stamp", async () => {
    const sent: Request[] = [];
    const fetch = async (request: Request) => {
      sent.push(request);
      return sent.length === 1
        ? new Response(null, { status: 302, headers: { Location: "/999/boards/2" } })
        : json(board(2));
    };
    // A client refuses configure under any executor; the default executor
    // runs it when called directly, as an app's executor wrapping it would.
    const configured: string[] = [];
    const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch });
    const options = { headers: { "X-Tag": "a" }, configure: (request: Request) => {
      configured.push(request.url);
      request.headers.append("X-Signed", `${request.method} ${new URL(request.url).pathname}`);
    } };
    const response = await execute(hand({
      url: `${BASE_URL}/boards/1`,
      headers: new Headers({ "X-Tag": "a" }),
      requestOptions: options,
    }));
    expect(response.status).toBe(200);
    expect(configured).toEqual([`${BASE_URL}/boards/1`, `${BASE_URL}/boards/2`]);
    expect(sent.map((r) => r.headers.get("X-Signed"))).toEqual(["GET /999/boards/1", "GET /999/boards/2"]);
    expect(sent.map((r) => r.headers.get("X-Tag"))).toEqual(["a", "a"]);
    expect(sent.map((r) => r.headers.get("Authorization"))).toEqual(["Bearer t", "Bearer t"]);
  });
});

describe("a walk whose first page was redirected, over a fetch that builds its responses", () => {
  // Response.json() has an empty url. The first page moved to another
  // directory, so its relative next link resolves against the URL that hop
  // was sent to, never the one the SDK first built.
  function movedFetch() {
    const sent: string[] = [];
    const fetch = async (request: Request) => {
      sent.push(request.url);
      const path = new URL(request.url).pathname + new URL(request.url).search;
      let response: Response;
      if (path === "/999/boards.json") {
        response = new Response(null, { status: 302, headers: { Location: "/999/archive/boards.json" } });
      } else if (path === "/999/archive/boards.json") {
        response = Response.json([board(1)], { headers: { Link: '<boards.json?page=2>; rel="next"' } });
      } else {
        response = Response.json([board(2)]);
      }
      expect(response.url).toBe("");
      return response;
    };
    return { sent, fetch };
  }
  const expected = [`${BASE_URL}/boards.json`, `${BASE_URL}/archive/boards.json`, `${BASE_URL}/archive/boards.json?page=2`];

  it("under the default executor", async () => {
    const { sent, fetch } = movedFetch();
    const client = createFizzyClient({ baseUrl: BASE_URL, executor: defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch }) });
    const boards = await client.boards.list();
    expect(boards.map((b) => b.id)).toEqual(["1", "2"]);
    expect(sent).toEqual(expected);
  });

  it("on the default stack", async () => {
    const { sent, fetch } = movedFetch();
    const client = createFizzyClient({ baseUrl: BASE_URL, accessToken: "t", fetch });
    const boards = await client.boards.list();
    expect(boards.map((b) => b.id)).toEqual(["1", "2"]);
    expect(sent).toEqual(expected);
  });

  it("hands back the hop's URL from the default executor called directly", async () => {
    const { fetch } = movedFetch();
    const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch });
    const response = await execute(hand({ url: `${BASE_URL}/boards.json` }));
    expect(response.url).toBe(`${BASE_URL}/archive/boards.json`);
  });
});

describe("an executor rejecting with a falsy value", () => {
  // openapi-fetch rethrows a fetch rejection only when it is truthy, and reads
  // a response that isn't there otherwise: the caller must still get exactly
  // the value the executor rejected with.
  const falsy: unknown[] = [false, 0, -0, 0n, "", null, undefined, NaN];
  for (const value of falsy) {
    const label = typeof value === "bigint" ? "0n" : Object.is(value, -0) ? "-0" : typeof value === "string" ? '""' : String(value);
    it(`reaches the caller as that value, and the hooks as an Error carrying it (${label})`, async () => {
      const ends: unknown[] = [];
      const client = createFizzyClient({
        baseUrl: BASE_URL,
        executor: () => Promise.reject(value),
        hooks: { onRequestEnd: (_info, result) => { ends.push(result.error); } },
      });
      expect(await rejection(client.boards.get("1"))).toBe(value);
      expect(await rejection(client.GET("/boards/{boardId}", { params: { path: { boardId: "1" } } }))).toBe(value);
      expect(await rejection(client.raw.GET("/boards/{boardId}", { params: { path: { boardId: "1" } } }))).toBe(value);
      expect(await rejection(new BoardsService(client.raw).get("1"))).toBe(value);
      expect(ends).toHaveLength(4);
      for (const end of ends) {
        expect(end).toBeInstanceOf(Error);
        expect((end as Error).cause).toBe(value);
      }
    });

    it(`reaches the caller as that value from a walk's second page (${label})`, async () => {
      const client = createFizzyClient({
        baseUrl: BASE_URL,
        executor: recording((_r, n) => n === 1
          ? json([board(1)], { headers: { Link: `<${BASE_URL}/boards.json?page=2>; rel="next"` } })
          : Promise.reject(value)).executor,
      });
      expect(await rejection(client.boards.list())).toBe(value);
    });
  }
});

describe("a walk's follow-up pages under an executor fire the request hooks", () => {
  const page2 = `${BASE_URL}/boards.json?page=2`;
  const first = () => json([board(1)], { headers: { Link: `<${page2}>; rel="next"` } });
  function recordingHooks() {
    const events: string[] = [];
    const ends: RequestResult[] = [];
    const hooks = {
      onRequestStart: (info: RequestInfo) => { events.push(`start ${info.method} ${info.url} ${info.attempt}`); },
      onRequestEnd: (info: RequestInfo, result: RequestResult) => {
        events.push(`end ${info.url} ${result.statusCode}`);
        ends.push(result);
      },
    };
    return { events, ends, hooks };
  }

  it("a start and an end for each page's execute", async () => {
    const { seen, executor } = recording((_r, n) => n === 1 ? first() : json([board(2)]));
    const { events, hooks } = recordingHooks();
    const client = createFizzyClient({ baseUrl: BASE_URL, executor, hooks });

    const boards = await client.boards.list();

    expect(boards.map((b) => b.id)).toEqual(["1", "2"]);
    expect(seen).toHaveLength(2);
    expect(events).toEqual([
      `start GET ${BASE_URL}/boards.json 1`,
      `end ${BASE_URL}/boards.json 200`,
      `start GET ${page2} 1`,
      `end ${page2} 200`,
    ]);
  });

  it("a page cancelled while the executor waits on it still ends, with the caller's error", async () => {
    let reached!: () => void;
    const waiting = new Promise<void>((resolve) => { reached = resolve; });
    const { seen, executor } = recording((r, n) => {
      if (n === 1) return first();
      reached();
      return new Promise<Response>((_resolve, reject) => {
        r.signal!.addEventListener("abort", () => reject(r.signal!.reason), { once: true });
      });
    });
    const { events, ends, hooks } = recordingHooks();
    const client = createFizzyClient({ baseUrl: BASE_URL, executor, hooks });
    const controller = new AbortController();

    const walk = rejection(client.boards.list(undefined, { signal: controller.signal }));
    await waiting;
    controller.abort();
    const error = await walk;

    expect(seen).toHaveLength(2);
    expect(events).toEqual([
      `start GET ${BASE_URL}/boards.json 1`,
      `end ${BASE_URL}/boards.json 200`,
      `start GET ${page2} 1`,
      `end ${page2} 0`,
    ]);
    expect(ends[1]!.error).toBe(error);
  });
});

describe("an only-if-cached mark follows the call a reused Response answered, never the object", () => {
  // One empty 504, handed back again and again, as an executor or transport
  // that keeps a canned answer would: the classification must come from the
  // request each call sent, not from what an earlier call left on the object.
  const shared = () => new Response(null, { status: 504 });
  const cacheOnly = { headers: { "Cache-Control": "only-if-cached" } };
  const codeOf = (error: unknown) => (error as FizzyError).code;

  it("an executor's reused 504: cache-only then plain is a retryable api_error; plain then cache-only is still cache_miss", async () => {
    const reused = shared();
    const client = createFizzyClient({ baseUrl: BASE_URL, executor: async () => reused });
    expect(codeOf(await rejection(client.boards.get("1", cacheOnly)))).toBe("cache_miss");
    const plain = await rejection(client.boards.get("1"));
    expect(codeOf(plain)).toBe("api_error");
    expect((plain as FizzyError).retryable).toBe(true);
    expect(codeOf(await rejection(client.boards.get("1", cacheOnly)))).toBe("cache_miss");
  });

  it("an executor's reused 504 answering overlapping calls classifies each by its own request, in either order", async () => {
    for (const order of [[true, false], [false, true]]) {
      const reused = shared();
      let release!: () => void;
      const gate = new Promise<void>((resolve) => { release = resolve; });
      let entered = 0;
      const client = createFizzyClient({
        baseUrl: BASE_URL,
        executor: async () => { if (++entered === 2) release(); await gate; return reused; },
      });
      const [first, second] = await Promise.all(
        order.map((cached) => rejection(client.boards.get("1", cached ? cacheOnly : undefined))),
      );
      expect([codeOf(first), codeOf(second)]).toEqual(order.map((cached) => (cached ? "cache_miss" : "api_error")));
    }
  });

  it("the default executor's transport reusing a 504: a plain call after a cache-only one is retried under a policy that retries 504", async () => {
    const reused = shared();
    let sends = 0;
    const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch: async () => { sends++; return reused; } });
    const policy = { maxAttempts: 3, retryOn: [504], baseDelayMs: 0, backoff: "constant" as const };
    const cached = await execute(hand({
      url: `${BASE_URL}/boards/1`,
      headers: new Headers({ Accept: "application/json", "Cache-Control": "only-if-cached" }),
      retryPolicy: policy,
    }));
    expect(cached.status).toBe(504);
    expect(sends).toBe(1);
    sends = 0;
    await execute(hand({ url: `${BASE_URL}/boards/1`, retryPolicy: policy }));
    expect(sends).toBe(3);
  });

  it("the default stack's transport reusing a 504: cache-only then plain is a retryable api_error", async () => {
    const reused = shared();
    const client = createFizzyClient({ baseUrl: BASE_URL, accessToken: "t", fetch: async () => reused });
    expect(codeOf(await rejection(client.boards.get("1", cacheOnly)))).toBe("cache_miss");
    const plain = await rejection(client.boards.get("1"));
    expect(codeOf(plain)).toBe("api_error");
    expect((plain as FizzyError).retryable).toBe(true);
  });

  it("an app executor replaying, for a plain read, the 504 the default executor gave a cache-only one maps it to a retryable api_error", async () => {
    const inner = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch: async () => shared() });
    let kept: Response | undefined;
    const client = createFizzyClient({
      baseUrl: BASE_URL,
      executor: async (request) => (kept ??= await inner(request)),
    });
    expect(codeOf(await rejection(client.boards.get("1", cacheOnly)))).toBe("cache_miss");
    const plain = await rejection(client.boards.get("1"));
    expect(codeOf(plain)).toBe("api_error");
    expect((plain as FizzyError).retryable).toBe(true);
  });
});

describe("a call's signal reaches the executor, whichever client made the call", () => {
  function recordingHooks() {
    const events: string[] = [];
    const hooks = {
      onRequestStart: (info: RequestInfo) => { events.push(`start ${info.method} ${info.url} ${info.attempt}`); },
      onRequestEnd: (info: RequestInfo, result: RequestResult) => { events.push(`end ${info.url} ${result.statusCode}`); },
    };
    return { events, hooks };
  }

  /** An executor that waits for its request's signal, after telling the test it has the request. */
  function waitingForAbort() {
    let reached!: () => void;
    const waiting = new Promise<void>((resolve) => { reached = resolve; });
    const { seen, executor } = recording((r) => {
      reached();
      return new Promise<Response>((_resolve, reject) => {
        if (!r.signal) return; // never settles: the test fails on its timeout
        if (r.signal.aborted) return reject(r.signal.reason);
        r.signal.addEventListener("abort", () => reject(r.signal!.reason), { once: true });
      });
    });
    return { seen, executor, waiting };
  }

  const calls = {
    generated: (client: ReturnType<typeof createFizzyClient>, signal: AbortSignal) => client.boards.get("1", { signal }),
    raw: (client: ReturnType<typeof createFizzyClient>, signal: AbortSignal) =>
      client.raw.GET("/boards/{boardId}" as never, { params: { path: { boardId: "1" } }, signal } as never),
  };

  for (const [kind, call] of Object.entries(calls)) {
    it(`${kind}: a signal already aborted reaches the executor, and the call rejects with its reason`, async () => {
      const { seen, executor } = waitingForAbort();
      const client = createFizzyClient({ baseUrl: BASE_URL, executor });
      const controller = new AbortController();
      // A timeout's reason (AbortSignal.timeout's), which mapExecutorError
      // would make a network error unless it knows the call was aborted.
      const reason = new DOMException("timed out first", "TimeoutError");
      controller.abort(reason);

      const error = await rejection(call(client, controller.signal) as Promise<unknown>);

      expect(error).toBe(reason);
      expect(seen.length).toBeLessThanOrEqual(1);
      if (seen.length === 1) expect(seen[0]!.signal?.aborted).toBe(true);
    });

    it(`${kind}: an abort mid-send reaches the executor, and the call rejects with its reason; hooks pair`, async () => {
      const { seen, executor, waiting } = waitingForAbort();
      const { events, hooks } = recordingHooks();
      const client = createFizzyClient({ baseUrl: BASE_URL, executor, hooks });
      const controller = new AbortController();
      const reason = new DOMException("timed out mid-send", "TimeoutError");

      const pending = rejection(call(client, controller.signal) as Promise<unknown>);
      await waiting;
      controller.abort(reason);
      const error = await pending;

      expect(error).toBe(reason);
      expect(seen).toHaveLength(1);
      expect(seen[0]!.signal?.aborted).toBe(true);
      expect(events).toEqual([`start GET ${BASE_URL}/boards/1 1`, `end ${BASE_URL}/boards/1 0`]);
    });
  }
});

describe("the default executor joining a call's signal with its timeout", () => {
  beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
  afterEach(() => server.resetHandlers());
  afterAll(() => server.close());

  it("on the fallback (no AbortSignal.any), a send's timeout firing detaches the listener on the caller's reused signal", () => {
    const caller = new AbortController();
    const baseline = getEventListeners(caller.signal, "abort").length;
    const timeouts = Array.from({ length: 12 }, () => new AbortController());
    const joined = timeouts.map((timeout) => eitherAborts(caller.signal, timeout.signal));
    const reason = new DOMException("deadline", "TimeoutError");
    for (const timeout of timeouts) timeout.abort(reason);
    expect(joined.every((signal) => signal.aborted && signal.reason === reason)).toBe(true);
    expect(getEventListeners(caller.signal, "abort").length).toBe(baseline);
  });

  it("leaves no listener on a generated call's reused signal after each send, where the runtime has AbortSignal.any", async () => {
    server.use(http.get(`${BASE_URL}/boards/1`, () => HttpResponse.json({ id: "1" })));
    const client = createFizzyClient({ baseUrl: BASE_URL, executor: defaultExecutor({ accessToken: "t", baseUrl: BASE_URL }) });
    const signal = new AbortController().signal;
    const baseline = getEventListeners(signal, "abort").length;
    for (let i = 0; i < 12; i++) {
      await client.boards.get("1", { signal });
    }
    // The Requests that carried the signal hold listeners until collected.
    await collectGarbage();
    expect(getEventListeners(signal, "abort").length).toBeLessThanOrEqual(baseline + 1);
  });

  it("sends a raw call on a runtime without AbortSignal.any (Node 20.0 to 20.2), though every raw call carries its native Request's signal", async () => {
    let n = 0;
    server.use(http.get(`${BASE_URL}/boards/1`, () => { n++; return HttpResponse.json({ id: "1" }); }));
    const client = createFizzyClient({ baseUrl: BASE_URL, executor: defaultExecutor({ accessToken: "t", baseUrl: BASE_URL }) });
    const any = AbortSignal.any;
    Object.defineProperty(AbortSignal, "any", { value: undefined, configurable: true, writable: true });
    try {
      const { response } = await (client.raw.GET("/boards/{boardId}" as never, { params: { path: { boardId: "1" } } } as never) as Promise<{ response: Response }>);
      expect(response.status).toBe(200);
      expect(n).toBe(1);
    } finally {
      Object.defineProperty(AbortSignal, "any", { value: any, configurable: true, writable: true });
    }
  });
});
