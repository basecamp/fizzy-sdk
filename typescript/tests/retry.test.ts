/**
 * The retry loops' Retry-After ceiling (the client's middleware and the
 * default executor) and which requests the client's middleware resends.
 */
import { describe, it, expect } from "vitest";
import {
  createFizzyClient,
  defaultExecutor,
  errorFromResponse,
  retryPolicyFor,
  FizzyError,
  type ExecutorRequest,
} from "../src/index.js";
import { MAX_RETRY_AFTER_SECONDS } from "../src/retry.js";

const ORIGIN = "https://fizzy.example.test";
const BASE_URL = `${ORIGIN}/999`;
const board = (id: number) => ({
  id: String(id), name: `Board ${id}`, all_access: true, created_at: "2026-01-01T00:00:00Z", url: `${BASE_URL}/boards/${id}`,
});
const json = (body: unknown, init: ResponseInit = {}) =>
  new Response(JSON.stringify(body), { ...init, headers: { "Content-Type": "application/json", ...(init.headers ?? {}) } });

/** A fetch answering each request with the next of `answers` (the last repeats), recording what was sent. */
function scripted(answers: (() => Response)[]) {
  const sent: Request[] = [];
  const fetch = async (request: Request) => {
    sent.push(request);
    return answers[Math.min(sent.length, answers.length) - 1]!();
  };
  return { sent, fetch };
}

async function rejection(promise: Promise<unknown>): Promise<FizzyError> {
  const error = await promise.then(() => undefined, (e: unknown) => e);
  expect(error).toBeInstanceOf(FizzyError);
  return error as FizzyError;
}

const tooMany = (retryAfter: string) => () => json({ error: "slow down" }, { status: 429, headers: { "Retry-After": retryAfter } });

// Each is past the ceiling: a day, a delta wider than 32 bits, one wider
// than any integer type, and a date in the far future.
const PAST_THE_CEILING: [string, number][] = [
  ["86400", 86400],
  ["99999999999", 2_147_483_647],
  ["1234567890123456789012345", 2_147_483_647],
  ["Fri, 31 Dec 9999 23:59:59 GMT", 2_147_483_647],
];

describe("Retry-After past the ceiling", () => {
  it("is 60 seconds", () => {
    expect(MAX_RETRY_AFTER_SECONDS).toBe(60);
  });

  describe("the client's retry", () => {
    it.each(PAST_THE_CEILING)("is not waited out: Retry-After %s comes back as rate_limit after one request", async (value, reported) => {
      const t = scripted([tooMany(value), () => json(board(1))]);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
      const started = Date.now();
      const error = await rejection(client.boards.get("1"));
      expect(Date.now() - started).toBeLessThan(2000);
      expect(t.sent).toHaveLength(1);
      expect(error.code).toBe("rate_limit");
      expect(error.retryAfter).toBe(reported);
    });

    it("waits out a Retry-After at or under the ceiling and retries", async () => {
      const t = scripted([tooMany("1"), () => json(board(1))]);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
      const started = Date.now();
      const result = await client.boards.get("1");
      expect(Date.now() - started).toBeGreaterThanOrEqual(950);
      expect(result.id).toBe("1");
      expect(t.sent).toHaveLength(2);
    });

    it("does not report a retry it will not make", async () => {
      const t = scripted([tooMany("86400")]);
      const retries: number[] = [];
      const client = createFizzyClient({
        accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch,
        hooks: { onRetry: (_info, _attempt, _error, delay) => { retries.push(delay); } },
      });
      await rejection(client.boards.get("1"));
      expect(retries).toEqual([]);
    });
  });

  describe("the default executor", () => {
    const hand = (): ExecutorRequest => ({
      operation: { service: "Board", operation: "GetBoard", resourceType: "board", isMutation: false },
      method: "GET",
      url: `${BASE_URL}/boards/1`,
      headers: new Headers({ Accept: "application/json" }),
      body: null,
      idempotent: true,
      retryPolicy: retryPolicyFor("GetBoard", true),
      requestOptions: {},
      signal: undefined,
    });

    it.each(PAST_THE_CEILING)("is not waited out: Retry-After %s is the final answer after one request", async (value) => {
      const t = scripted([tooMany(value), () => json(board(1))]);
      const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
      const started = Date.now();
      const response = await execute(hand());
      expect(Date.now() - started).toBeLessThan(2000);
      expect(response.status).toBe(429);
      expect(response.headers.get("Retry-After")).toBe(value);
      expect(t.sent).toHaveLength(1);
    });

    it("waits out a Retry-After at or under the ceiling and retries", async () => {
      const t = scripted([tooMany("1"), () => json(board(1))]);
      const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
      const started = Date.now();
      const response = await execute(hand());
      expect(Date.now() - started).toBeGreaterThanOrEqual(950);
      expect(response.status).toBe(200);
      expect(t.sent).toHaveLength(2);
    });
  });
});

describe("Retry-After as the error reports it", () => {
  const reported = async (value: string) =>
    (await errorFromResponse(new Response(null, { status: 429, headers: { "Retry-After": value } }))).retryAfter;

  it("saturates a value too wide to hold at 2^31-1 seconds", async () => {
    expect(await reported("99999999999")).toBe(2_147_483_647);
    expect(await reported("9".repeat(400))).toBe(2_147_483_647);
    expect(await reported("Fri, 31 Dec 9999 23:59:59 GMT")).toBe(2_147_483_647);
  });

  it("is no value for a sign, a fraction or trailing text", async () => {
    for (const value of ["+5", "-5", "1.5", "5abc", "2099-01-01", ""]) {
      expect(await reported(value)).toBeUndefined();
    }
  });

  it("reads delta-seconds with leading zeros", async () => {
    expect(await reported(" 007 ")).toBe(7);
  });
});

describe("which requests the client resends", () => {
  it("sends an unmapped POST once", async () => {
    const t = scripted([() => json({ error: "busy" }, { status: 503 }), () => json({})]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
    const { response } = await (client.raw.POST("/not/a/route.json" as never, { body: { a: 1 } } as never) as Promise<{ response: Response }>);
    expect(response.status).toBe(503);
    expect(t.sent).toHaveLength(1);
  });

  it("still retries an unmapped GET", async () => {
    const t = scripted([tooMany("0"), () => json({})]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
    const { response } = await (client.raw.GET("/not/a/route.json" as never, {} as never) as Promise<{ response: Response }>);
    expect(response.status).toBe(200);
    expect(t.sent).toHaveLength(2);
  });

  // A non-numeric id leaves the path unmapped: the call's own operation decides.
  it.each(["1", "abc123"])("still retries a PATCH its operation declares naturally idempotent (board %s)", async (id) => {
    const t = scripted([tooMany("0"), () => json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
    await client.boards.update(id, { name: "Renamed" } as never);
    expect(t.sent.map((r) => r.method)).toEqual(["PATCH", "PATCH"]);
  });

  it("sends a POST to a path the route table does not map once (board abc123)", async () => {
    const t = scripted([() => json({ error: "busy" }, { status: 503 }), () => json({})]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
    await rejection(client.columns.create("abc123", { name: "Doing" } as never));
    expect(t.sent).toHaveLength(1);
  });
});

const busy = (retryAfter?: string) => () =>
  json({ error: "busy" }, { status: 503, headers: retryAfter === undefined ? {} : { "Retry-After": retryAfter } });

describe("Retry-After on a 503", () => {
  describe("the client's retry", () => {
    // Two seconds: longer than the first backoff (1s plus jitter), so only the
    // server's value accounts for the wait.
    it("waits out a Retry-After at or under the ceiling and retries", async () => {
      const t = scripted([busy("2"), () => json(board(1))]);
      const delays: number[] = [];
      const client = createFizzyClient({
        accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch,
        hooks: { onRetry: (_info, _attempt, _error, delay) => { delays.push(delay); } },
      });
      const started = Date.now();
      const result = await client.boards.get("1");
      expect(Date.now() - started).toBeGreaterThanOrEqual(1950);
      expect(delays).toEqual([2000]);
      expect(result.id).toBe("1");
      expect(t.sent).toHaveLength(2);
    });

    it.each(PAST_THE_CEILING)("is not waited out: Retry-After %s comes back as the 503 after one request", async (value, reported) => {
      const t = scripted([busy(value), () => json(board(1))]);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
      const started = Date.now();
      const error = await rejection(client.boards.get("1"));
      expect(Date.now() - started).toBeLessThan(900);
      expect(t.sent).toHaveLength(1);
      expect(error.code).toBe("api_error");
      expect(error.httpStatus).toBe(503);
      expect(error.retryAfter).toBe(reported);
    });

    it.each(["0", "soon"])("backs off as before for a Retry-After of %s", async (value) => {
      const t = scripted([busy(value), () => json(board(1))]);
      const delays: number[] = [];
      const client = createFizzyClient({
        accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch,
        hooks: { onRetry: (_info, _attempt, _error, delay) => { delays.push(delay); } },
      });
      await client.boards.get("1");
      expect(delays).toHaveLength(1);
      expect(delays[0]).toBeGreaterThanOrEqual(1000);
      expect(delays[0]).toBeLessThan(1100);
    });

    it("still sends a POST once", async () => {
      const t = scripted([busy("1"), () => json({})]);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
      await rejection(client.columns.create("1", { name: "Doing" } as never));
      expect(t.sent).toHaveLength(1);
    });
  });

  describe("the default executor", () => {
    const hand = (): ExecutorRequest => ({
      operation: { service: "Board", operation: "GetBoard", resourceType: "board", isMutation: false },
      method: "GET",
      url: `${BASE_URL}/boards/1`,
      headers: new Headers({ Accept: "application/json" }),
      body: null,
      idempotent: true,
      retryPolicy: retryPolicyFor("GetBoard", true),
      requestOptions: {},
      signal: undefined,
    });

    it("waits out a Retry-After at or under the ceiling and retries", async () => {
      const t = scripted([busy("2"), () => json(board(1))]);
      const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
      const started = Date.now();
      const response = await execute(hand());
      expect(Date.now() - started).toBeGreaterThanOrEqual(1950);
      expect(response.status).toBe(200);
      expect(t.sent).toHaveLength(2);
    });

    it.each(PAST_THE_CEILING)("is not waited out: Retry-After %s is the final answer after one request", async (value) => {
      const t = scripted([busy(value), () => json(board(1))]);
      const execute = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
      const started = Date.now();
      const response = await execute(hand());
      expect(Date.now() - started).toBeLessThan(900);
      expect(response.status).toBe(503);
      expect(t.sent).toHaveLength(1);
    });
  });
});

describe("the retry policy the client's retry follows", () => {
  // GetBoard declares 500 retryable; the default policy does not. A board id
  // that is not a number leaves the path unmapped, so only the operation the
  // call bound to its request names the policy.
  it.each(["1", "abc123"])("is the call's operation's, for board %s", async (id) => {
    expect(retryPolicyFor("GetBoard", true).retryOn).toContain(500);
    const t = scripted([() => json({ error: "oops" }, { status: 500 }), () => json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
    await client.boards.get(id);
    expect(t.sent).toHaveLength(2);
  });

  it("is the default for a raw GET no operation names", async () => {
    const t = scripted([() => json({ error: "oops" }, { status: 500 }), () => json({})]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
    const { response } = await (client.raw.GET("/not/a/route.json" as never, {} as never) as Promise<{ response: Response }>);
    expect(response.status).toBe(500);
    expect(t.sent).toHaveLength(1);
  });
});
