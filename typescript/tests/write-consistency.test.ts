/**
 * Fizzy's own cases for read-your-writes tokens and idempotency keys
 * (basecamp-sdk SPEC §13), beside the ported idempotency-key and
 * read-your-writes tests: the inertness bar against a server that knows
 * neither, account clients sharing one client's state, the operation a
 * create is keyed by, and the probe's root-scoped path.
 */
import { describe, it, expect } from "vitest";
import {
  FizzyError,
  FRESHNESS_MODE,
  NotConfirmedError,
  OutcomeUnknownError,
  TimeoutError,
  createFizzyClient,
  markNotModified,
  type ExecutorRequest,
} from "../src/index.js";

const BASE = "https://fizzy.example.test/999";
const UUID_V7 = /^"[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"$/;
const HONOURED = { "Idempotency-Key-Honored": "?1" };

interface Seen {
  method: string;
  path: string;
  headers: Record<string, string>;
  body: string;
}

/** A server from before this change: it answers every request and sends neither header. */
function todaysServer(override?: (request: Request) => Response | "network" | undefined) {
  const seen: Seen[] = [];
  const fetch = async (request: Request): Promise<Response> => {
    seen.push({
      method: request.method,
      path: new URL(request.url).pathname,
      headers: Object.fromEntries(request.headers),
      body: request.body ? await request.clone().text() : "",
    });
    const custom = override?.(request);
    if (custom === "network") throw new TypeError("fetch failed");
    if (custom) return custom;
    if (request.method === "DELETE" || request.url.includes("/closure")) return new Response(null, { status: 204 });
    return Response.json({ id: "b1", number: 1, name: "B", title: "T" }, { status: request.method === "POST" ? 201 : 200 });
  };
  return { fetch, seen };
}

describe("inert against a server that sends neither header", () => {
  it("every request is what it was, but a create's one minted Idempotency-Key", async () => {
    const { fetch, seen } = todaysServer();
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    await client.boards.get("b1");
    await client.boards.update("b1", { name: "B" });
    await client.cards.close(1);
    await client.cards.create({ title: "T", boardId: "b1" });
    await client.boards.get("b1");
    await client.columns.create("b1", { name: "C" });
    await client.boards.delete("b1");

    // No probe: every create was answered.
    expect(seen.map((s) => `${s.method} ${s.path}`)).toEqual([
      "GET /999/boards/b1",
      "PATCH /999/boards/b1",
      "POST /999/cards/1/closure.json",
      "POST /999/cards.json",
      "GET /999/boards/b1",
      "POST /999/boards/b1/columns.json",
      "DELETE /999/boards/b1",
    ]);
    // Every header each request carried before this change, and no other,
    // but the key on the two creates (and the X-Request-Id writes carry).
    const names = (s: Seen) => Object.keys(s.headers).sort().join(",");
    const base = "accept,authorization,content-type,user-agent";
    expect(seen.map(names)).toEqual([
      base,
      `${base},x-request-id`,
      `${base},x-request-id`,
      "accept,authorization,content-type,idempotency-key,user-agent,x-request-id",
      base,
      "accept,authorization,content-type,idempotency-key,user-agent,x-request-id",
      base,
    ]);
    for (const s of seen) {
      // No token rides, so no no-cache either.
      expect(s.headers["fresh-after"], `${s.method} ${s.path}`).toBeUndefined();
      expect(s.headers["cache-control"], `${s.method} ${s.path}`).toBeUndefined();
    }
    // The two creates (one under a board id the path map cannot read) carry
    // a key each, a different one; nothing else does.
    const keys = seen.map((s) => s.headers["idempotency-key"]);
    expect(keys.filter((k) => k !== undefined)).toHaveLength(2);
    expect(keys[3]).toMatch(UUID_V7);
    expect(keys[5]).toMatch(UUID_V7);
    expect(keys[3]).not.toBe(keys[5]);
    expect(client.freshAfter.tokens()).toEqual([]);
  });

  it("the only other request is one GetMyIdentity, at the server root, after a create's lost answer", async () => {
    let lose = true;
    const { fetch, seen } = todaysServer((request) => {
      if (request.method === "POST" && lose) {
        lose = false;
        return "network";
      }
      return undefined;
    });
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    const error = await client.cards.create({ title: "T", boardId: "b1" }).catch((e: unknown) => e);
    expect(seen.map((s) => `${s.method} ${s.path}`)).toEqual(["POST /999/cards.json", "GET /my/identity.json"]);
    expect(seen[1]!.headers["idempotency-key"]).toBeUndefined();
    expect(seen[1]!.headers.authorization).toBe("Bearer tok");
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("network");
    expect((error as FizzyError).retryable).toBe(false);
    expect((error as FizzyError).idempotencyKey).toBe(seen[0]!.headers["idempotency-key"]);
    // The probe's 2xx without the header made the origin not honoured: the
    // next lost answer is not probed.
    lose = true;
    await client.cards.create({ title: "T", boardId: "b1" }).catch(() => {});
    expect(seen).toHaveLength(3);
  });

  it("a create that ends at a status error keeps its code and message, and gains the key", async () => {
    const { fetch, seen } = todaysServer((request) =>
      request.method === "POST" ? Response.json({ error: "Conflict here" }, { status: 409 }) : undefined);
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    const error = (await client.cards.create({ title: "T", boardId: "b1" }).catch((e: unknown) => e)) as FizzyError;
    expect(error).not.toBeInstanceOf(OutcomeUnknownError);
    expect(error.code).toBe("api_error");
    expect(error.httpStatus).toBe(409);
    expect(error.idempotencyKey).toBe(seen[0]!.headers["idempotency-key"]);
  });
});

describe("account clients", () => {
  it("share their parent's jar and key support", async () => {
    let honour = true;
    const { fetch, seen } = todaysServer((request) => {
      if (request.method === "PATCH") return Response.json({ id: "b1" }, { headers: { "Fresh-After": "v1.w", ...HONOURED } });
      if (request.method === "POST" && honour) {
        honour = false;
        return Response.json({ error: "busy" }, { status: 503, headers: { ...HONOURED, "Retry-After": "0" } });
      }
      return undefined;
    });
    const parent = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    await parent.boards.update("b1", { name: "B" });
    const other = parent.forAccount("777");
    expect(other.freshAfter.tokens()).toEqual(["v1.w"]);
    await other.boards.get("b1");
    expect(seen[1]!.path).toBe("/777/boards/b1");
    expect(seen[1]!.headers["fresh-after"]).toBe("v1.w");
    // Support learned by the parent: the account client's create is resent.
    await other.cards.create({ title: "T", boardId: "b1" });
    expect(seen.slice(2).map((s) => `${s.method} ${s.path}`)).toEqual(["POST /777/cards.json", "POST /777/cards.json"]);
    expect(seen[2]!.headers["idempotency-key"]).toBe(seen[3]!.headers["idempotency-key"]);
    // And the handle on the account client is the same jar.
    other.freshAfter.clear();
    expect(parent.freshAfter.tokens()).toEqual([]);
  }, 10_000);

  it("another client starts empty and unknown", async () => {
    const { fetch } = todaysServer(() => Response.json({}, { headers: { "Fresh-After": "v1.w", ...HONOURED } }));
    const first = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    await first.boards.update("b1", { name: "B" });
    const second = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    expect(second.freshAfter.tokens()).toEqual([]);
  });
});

describe("which POSTs carry a key", () => {
  it("a raw call to a mapped create is keyed; one to no mapped operation is not", async () => {
    const { fetch, seen } = todaysServer();
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    await client.POST("/cards.json" as never, { body: { card: { title: "T" } } } as never);
    await client.POST("/no/such/route.json" as never, {} as never);
    expect(seen[0]!.headers["idempotency-key"]).toMatch(UUID_V7);
    expect(seen[1]!.headers["idempotency-key"]).toBeUndefined();
  });

  it("the session operations carry a key and are still sent once", async () => {
    let sends = 0;
    const fetch = async (request: Request): Promise<Response> => {
      sends++;
      expect(request.headers.get("Idempotency-Key")).toMatch(UUID_V7);
      return Response.json({ error: "busy" }, { status: 503, headers: { ...HONOURED, "Retry-After": "0" } });
    };
    const client = createFizzyClient({ accessToken: "tok", baseUrl: "https://fizzy.example.test", fetch });
    await client.sessions.create({ emailAddress: "a@example.com" }).catch(() => {});
    await client.sessions.create({ emailAddress: "a@example.com" }).catch(() => {});
    expect(sends).toBe(2);
  });
});

describe("an app middleware that copies the response", () => {
  it("gives up the key: a refusal then maps as its status always did", async () => {
    const { fetch } = todaysServer((request) =>
      request.method === "POST"
        ? Response.json({ error: "gone", code: "idempotency_key_expired" }, { status: 410, headers: HONOURED })
        : undefined);
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    client.use({ onResponse: ({ response }) => new Response(response.body, response) });
    const error = (await client.cards.create({ title: "T", boardId: "b1" }).catch((e: unknown) => e)) as FizzyError;
    expect(error).not.toBeInstanceOf(OutcomeUnknownError);
    expect(error.code).toBe("api_error");
    expect(error.httpStatus).toBe(410);
  });
});

describe("a keyed create's abort", () => {
  /** A server that never answers: each request waits for its signal. */
  const hang = (request: Request) => new Promise<Response>((_, reject) => {
    if (request.signal.aborted) reject(request.signal.reason);
    request.signal.addEventListener("abort", () => reject(request.signal.reason), { once: true });
  });
  const client = () => createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch: hang, requestTimeoutMs: 200 });
  const abortSoon = () => {
    const controller = new AbortController();
    setTimeout(() => controller.abort(), 20);
    return controller.signal;
  };

  it("by the caller, through a raw call, passes as the caller's AbortError", async () => {
    const error = await client().POST("/cards.json" as never, { body: { card: { title: "T" } }, signal: abortSoon() } as never)
      .catch((e: unknown) => e);
    expect(error).not.toBeInstanceOf(FizzyError);
    expect((error as Error).name).toBe("AbortError");
  });

  it("by the caller, through a typed call, passes as the caller's AbortError", async () => {
    const error = await client().cards.create({ title: "T", boardId: "b1" }, { signal: abortSoon() }).catch((e: unknown) => e);
    expect(error).not.toBeInstanceOf(FizzyError);
    expect((error as Error).name).toBe("AbortError");
  });

  it("by the client's timeout is a network error carrying the key, raw or typed", async () => {
    const c = client();
    for (const call of [
      () => c.cards.create({ title: "T", boardId: "b1" }),
      () => c.POST("/cards.json" as never, { body: { card: { title: "T" } } } as never),
    ]) {
      const error = (await call().catch((e: unknown) => e)) as FizzyError;
      expect(error).toBeInstanceOf(FizzyError);
      expect(error.code).toBe("network");
      expect(error.retryable).toBe(false);
      expect(error.idempotencyKey).toMatch(UUID_V7);
    }
  });

  it("leaves a read's timeout the AbortError it always was", async () => {
    const error = await client().boards.get("b1").catch((e: unknown) => e);
    expect(error).not.toBeInstanceOf(FizzyError);
    expect((error as Error).name).toBe("AbortError");
    expect((error as Error).message).toBe("This operation was aborted");
  });
});

describe("round-1 review fixes", () => {
  it("an executor's timeout on a keyed create is not retryable and carries the key; a read's stays retryable", async () => {
    const executor = async () => { throw new TimeoutError(); };
    const client = createFizzyClient({ accountId: "999", baseUrl: BASE, executor });
    const create = (await client.cards.create({ title: "T", boardId: "b1" }).catch((e: unknown) => e)) as FizzyError;
    expect(create.code).toBe("network");
    expect(create.retryable).toBe(false);
    expect(create.idempotencyKey).toMatch(UUID_V7);
    const read = (await client.boards.get("b1").catch((e: unknown) => e)) as FizzyError;
    expect(read.code).toBe("network");
    expect(read.retryable).toBe(true);
  });

  it("an executor's revalidated 200 withdraws no key support", async () => {
    const seen: ExecutorRequest[] = [];
    const executor = async (request: ExecutorRequest) => {
      seen.push(request);
      if (request.method === "POST") return Response.json({ id: "c1", number: 1, title: "T" }, { status: 201, headers: HONOURED });
      return markNotModified(Response.json({ id: "b1", name: "B" }));
    };
    const client = createFizzyClient({ accountId: "999", baseUrl: BASE, executor });
    await client.cards.create({ title: "T", boardId: "b1" });
    await client.boards.get("b1");
    await client.cards.create({ title: "T", boardId: "b1" });
    expect(seen[2]!.idempotent).toBe(true);
  });

  it("an honoured create's 503 waits its Retry-After", async () => {
    let n = 0;
    const { fetch, seen } = todaysServer((request) => {
      if (request.method !== "POST") return undefined;
      n++;
      return n === 1
        ? Response.json({ error: "later", code: "idempotency_unavailable" }, { status: 503, headers: { ...HONOURED, "Retry-After": "2" } })
        : Response.json({ id: "c1", number: 1, title: "T" }, { status: 201, headers: HONOURED });
    });
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    const start = performance.now();
    await client.cards.create({ title: "T", boardId: "b1" });
    expect(seen.filter((s) => s.method === "POST")).toHaveLength(2);
    expect(performance.now() - start).toBeGreaterThanOrEqual(1_950);
  });

  it("a caller's abort during the probe ends the create at once, as the caller's abort", async () => {
    const controller = new AbortController();
    const fetch = async (request: Request): Promise<Response> => {
      if (request.method === "POST") throw new TypeError("fetch failed");
      setTimeout(() => controller.abort(), 20);
      return new Promise<Response>((_, reject) => {
        if (request.signal.aborted) reject(request.signal.reason);
        request.signal.addEventListener("abort", () => reject(request.signal.reason), { once: true });
      });
    };
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch, requestTimeoutMs: 10_000 });
    const start = performance.now();
    const error = await client.cards.create({ title: "T", boardId: "b1" }, { signal: controller.signal }).catch((e: unknown) => e);
    expect(performance.now() - start).toBeLessThan(2_000);
    expect(error).not.toBeInstanceOf(FizzyError);
    expect((error as Error).name).toBe("AbortError");
  });

  it("a caller's only-if-cached read is cache-only: no token sent or captured, and require fails it", async () => {
    const replies: Record<string, string>[] = [{ "Fresh-After": "v1.write" }, { "Fresh-After": "v1.stored", Freshness: "fresh" }];
    const sent: Request[] = [];
    const fetch = async (request: Request): Promise<Response> => {
      sent.push(request);
      return Response.json({ id: "b1", name: "B" }, { headers: replies.shift() ?? {} });
    };
    const client = createFizzyClient({ accountId: "999", accessToken: "tok", baseUrl: BASE, fetch, enableRetry: false });
    await client.boards.update("b1", { name: "B" });
    const error = await client.boards
      .get("b1", { headers: { "Cache-Control": "only-if-cached" }, values: { [FRESHNESS_MODE]: "require" } })
      .catch((e: unknown) => e);
    expect(error).toBeInstanceOf(NotConfirmedError);
    expect((error as NotConfirmedError).freshness).toBe("unknown");
    expect(sent[1]!.headers.has("Fresh-After")).toBe(false);
    expect(client.freshAfter.tokens()).toEqual(["v1.write"]);
  });
});
