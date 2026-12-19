/**
 * basecamp-sdk SPEC §7 Gate 2: a POST whose operation is not idempotent is
 * retry-eligible only when it carries an Idempotency-Key and its client's API
 * origin honours keys, read at each retry decision. Until then its declared
 * retry block is inert metadata, and the create is sent once. Before this
 * gate the retry middleware read only the declared block, so a create was
 * sent once only because the spec happened to declare maxAttempts 1.
 */
import { afterEach, describe, expect, it } from "vitest";
import { createFizzyClient } from "../src/index.js";
import { metadata } from "../src/retry.js";

const ORIGIN = "https://fizzy.example.test";
const BASE = `${ORIGIN}/999`;

const declared = metadata.operations["CreateCard"]!.retry;
afterEach(() => {
  metadata.operations["CreateCard"]!.retry = declared;
});

const json = (body: unknown, status: number, extra: Record<string, string> = {}): Response =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Retry-After": "0", ...extra },
  });

const HONOURED = { "Idempotency-Key-Honored": "?1" };
const FAST = { maxAttempts: 3, baseDelayMs: 0, backoff: "constant", retryOn: [429, 503] } as const;

describe("a create that is not idempotent", () => {
  it("is sent once on a 503 though its block declares three attempts", async () => {
    metadata.operations["CreateCard"]!.retry = { ...FAST, retryOn: [...FAST.retryOn] };
    const seen: string[] = [];
    const keys: Array<string | null> = [];
    const fetch = async (request: Request): Promise<Response> => {
      seen.push(`${request.method} ${new URL(request.url).pathname}`);
      keys.push(request.headers.get("Idempotency-Key"));
      return json({ error: "busy" }, 503);
    };
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    await expect(client.cards.create({ title: "Once", boardId: "1" })).rejects.toBeTruthy();
    // Keyed, but the origin has not said it honours keys: one send, no probe
    // (a 503 is an answer).
    expect(seen).toEqual(["POST /999/cards.json"]);
    expect(keys[0]).toMatch(/^"[0-9a-f-]{36}"$/);
  });

  it("is resent under its one key on a 503 once the origin honours keys, up to its declared attempts", async () => {
    metadata.operations["CreateCard"]!.retry = { ...FAST, retryOn: [...FAST.retryOn] };
    const seen: string[] = [];
    const keys: Array<string | null> = [];
    const fetch = async (request: Request): Promise<Response> => {
      seen.push(`${request.method} ${new URL(request.url).pathname}`);
      keys.push(request.headers.get("Idempotency-Key"));
      return request.method === "GET" ? json({ id: "1" }, 200, HONOURED) : json({ error: "busy" }, 503, HONOURED);
    };
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    await client.boards.get("1");
    await expect(client.cards.create({ title: "Thrice", boardId: "1" })).rejects.toMatchObject({ httpStatus: 503 });
    expect(seen).toEqual(["GET /999/boards/1", ...Array(3).fill("POST /999/cards.json")]);
    expect(new Set(keys.slice(1)).size).toBe(1);
    expect(keys[1]).toMatch(/^"[0-9a-f-]{36}"$/);
  });

  it("is sent once again after a 2xx without the header withdraws support", async () => {
    metadata.operations["CreateCard"]!.retry = { ...FAST, retryOn: [...FAST.retryOn] };
    const replies = [json({ id: "1" }, 200, HONOURED), json({ id: "1" }, 200), json({ error: "busy" }, 503)];
    let sends = 0;
    const fetch = async (): Promise<Response> => {
      sends++;
      return replies.shift() ?? json({ error: "busy" }, 503);
    };
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    await client.boards.get("1");
    await client.boards.get("1");
    await expect(client.cards.create({ title: "Once", boardId: "1" })).rejects.toMatchObject({ httpStatus: 503 });
    expect(sends).toBe(3);
  });

  it("is sent once with retry disabled, though the origin honours keys", async () => {
    metadata.operations["CreateCard"]!.retry = { ...FAST, retryOn: [...FAST.retryOn] };
    let posts = 0;
    const fetch = async (request: Request): Promise<Response> => {
      if (request.method === "GET") return json({ id: "1" }, 200, HONOURED);
      posts++;
      return json({ error: "busy" }, 503, HONOURED);
    };
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch, enableRetry: false });
    await client.boards.get("1");
    await expect(client.cards.create({ title: "Once", boardId: "1" })).rejects.toBeTruthy();
    expect(posts).toBe(1);
  });

  it("leaves an idempotent POST's block in force", async () => {
    let sends = 0;
    const fetch = async (): Promise<Response> => {
      sends++;
      return sends === 1 ? json({ error: "busy" }, 503) : new Response(null, { status: 204 });
    };
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    await client.cards.close(7);
    expect(sends).toBe(2);
  });
});
