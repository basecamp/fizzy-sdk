/**
 * basecamp-sdk SPEC §7 Gate 2: a POST whose operation is not idempotent is
 * sent once, whatever retry block it declares. The block is inert metadata
 * until the origin honours Idempotency-Key. Before this gate the retry
 * middleware read only the declared block, so a create was sent once only
 * because the spec happened to declare maxAttempts 1.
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

const json = (body: unknown, status: number): Response =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Retry-After": "0" },
  });

describe("a create that is not idempotent", () => {
  it("is sent once on a 503 though its block declares three attempts", async () => {
    metadata.operations["CreateCard"]!.retry = {
      maxAttempts: 3, baseDelayMs: 0, backoff: "constant", retryOn: [429, 503],
    };
    const seen: string[] = [];
    const fetch = async (request: Request): Promise<Response> => {
      seen.push(`${request.method} ${new URL(request.url).pathname}`);
      return json({ error: "busy" }, 503);
    };
    const client = createFizzyClient({ accessToken: "tok", baseUrl: BASE, fetch });
    await expect(client.cards.create({ title: "Once", boardId: "1" })).rejects.toBeTruthy();
    expect(seen).toEqual(["POST /999/cards.json"]);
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
