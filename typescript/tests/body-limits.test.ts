/**
 * How much of an answer's body the SDK reads: a success body up to
 * MAX_RESPONSE_BODY_BYTES (past it the call is refused, and reading stops),
 * an error body up to MAX_ERROR_BODY_BYTES (past it the prefix stands in for
 * the body, and the status keeps its mapping).
 */
import { describe, it, expect } from "vitest";
import {
  createFizzyClient,
  defaultExecutor,
  errorFromResponse,
  FizzyError,
  type RequestExecutor,
} from "../src/index.js";
import { MAX_ERROR_BODY_BYTES, MAX_RESPONSE_BODY_BYTES } from "../src/body-limit.js";

const ORIGIN = "https://fizzy.example.test";
const BASE_URL = `${ORIGIN}/999`;
const MiB = 1024 * 1024;
const BOARD = JSON.stringify({
  id: "1", name: "Board 1", all_access: true, created_at: "2026-01-01T00:00:00Z", url: `${BASE_URL}/boards/1`,
});
const SPACES = new Uint8Array(MiB).fill(0x20);

/**
 * A body of `total` bytes: `prefix`, then spaces, generated a MiB at a time
 * as it is read (nothing is pulled before a read asks), counting what was
 * pulled and whether the reader cancelled it.
 */
function generated(prefix: string, total: number) {
  const head = new TextEncoder().encode(prefix);
  const state = { pulled: 0, cancelled: false };
  const stream = new ReadableStream<Uint8Array>({
    pull(controller) {
      if (state.pulled >= total) return controller.close();
      const size = Math.min(MiB, total - state.pulled);
      const chunk = state.pulled === 0
        ? (() => { const c = new Uint8Array(size).fill(0x20); c.set(head.subarray(0, size)); return c; })()
        : SPACES.subarray(0, size);
      state.pulled += size;
      controller.enqueue(chunk);
    },
    cancel() { state.cancelled = true; },
  }, { highWaterMark: 0 });
  return { stream, state };
}

const answer = (body: BodyInit | null, status = 200, headers: Record<string, string> = {}) =>
  new Response(body, { status, headers: { "Content-Type": "application/json", ...headers } });

function counting(respond: () => Response) {
  const sent: Request[] = [];
  return { sent, fetch: async (request: Request) => { sent.push(request); return respond(); } };
}

async function rejection(promise: Promise<unknown>): Promise<FizzyError> {
  const error = await promise.then(() => undefined, (e: unknown) => e);
  expect(error).toBeInstanceOf(FizzyError);
  return error as FizzyError;
}

describe("the limits", () => {
  it("are Go's: 50 MB for a success body, 1 MB for an error body", () => {
    expect(MAX_RESPONSE_BODY_BYTES).toBe(50 * MiB);
    expect(MAX_ERROR_BODY_BYTES).toBe(MiB);
  });
});

describe("a success body", () => {
  it("past the limit is refused, and reading stops there", async () => {
    const body = generated(BOARD, 200 * MiB);
    const t = counting(() => answer(body.stream));
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
    const error = await rejection(client.boards.get("1"));
    expect(error.code).toBe("api_error");
    expect(error.message).toContain(`${MAX_RESPONSE_BODY_BYTES} byte limit`);
    expect(error.retryable).toBe(false);
    expect(body.state.pulled).toBeLessThanOrEqual(MAX_RESPONSE_BODY_BYTES + 2 * MiB);
    expect(body.state.cancelled).toBe(true);
    expect(t.sent).toHaveLength(1);
  });

  it("declared past the limit is refused before any of it is read", async () => {
    const body = generated(BOARD, 200 * MiB);
    const t = counting(() => answer(body.stream, 200, { "Content-Length": String(MAX_RESPONSE_BODY_BYTES + 1) }));
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
    const error = await rejection(client.boards.get("1"));
    expect(error.message).toContain(`${MAX_RESPONSE_BODY_BYTES} byte limit`);
    expect(body.state.pulled).toBe(0);
    expect(t.sent).toHaveLength(1);
  });

  it("exactly at the limit reads whole", async () => {
    const body = generated(BOARD, MAX_RESPONSE_BODY_BYTES);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: async () => answer(body.stream) });
    const board = await client.boards.get("1");
    expect(board.name).toBe("Board 1");
    expect(body.state.pulled).toBe(MAX_RESPONSE_BODY_BYTES);
  });

  it("past the limit from an app's executor is refused too", async () => {
    const body = generated(BOARD, 200 * MiB);
    const executor: RequestExecutor = async () => answer(body.stream);
    const client = createFizzyClient({ baseUrl: BASE_URL, executor });
    const error = await rejection(client.boards.get("1"));
    expect(error.message).toContain(`${MAX_RESPONSE_BODY_BYTES} byte limit`);
    expect(body.state.pulled).toBeLessThanOrEqual(MAX_RESPONSE_BODY_BYTES + 2 * MiB);
  });

  it("past the limit through the default executor is refused", async () => {
    const body = generated(BOARD, 200 * MiB);
    const executor = defaultExecutor({ accessToken: "t", baseUrl: BASE_URL, fetch: async () => answer(body.stream) });
    const client = createFizzyClient({ baseUrl: BASE_URL, executor });
    const error = await rejection(client.boards.get("1"));
    expect(error.message).toContain(`${MAX_RESPONSE_BODY_BYTES} byte limit`);
    expect(body.state.pulled).toBeLessThanOrEqual(MAX_RESPONSE_BODY_BYTES + 2 * MiB);
  });

  it("past the limit on a follow-up page is refused", async () => {
    const page2 = generated("[]", 200 * MiB);
    let n = 0;
    const client = createFizzyClient({
      accessToken: "t", baseUrl: BASE_URL,
      fetch: async () => (++n === 1
        ? answer(JSON.stringify([JSON.parse(BOARD)]), 200, { Link: `<${BASE_URL}/boards.json?page=2>; rel="next"` })
        : answer(page2.stream)),
    });
    const error = await rejection(client.boards.list());
    expect(error.message).toContain(`${MAX_RESPONSE_BODY_BYTES} byte limit`);
    expect(page2.state.pulled).toBeLessThanOrEqual(MAX_RESPONSE_BODY_BYTES + 2 * MiB);
  });
});

describe("an error body", () => {
  it("past the limit is read to its prefix and keeps its status's mapping", async () => {
    const body = generated(JSON.stringify({ error: "Name is too long" }), 200 * MiB);
    const t = counting(() => answer(body.stream, 422));
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch });
    const error = await rejection(client.boards.update("1", { name: "x" } as never));
    expect(error.code).toBe("validation");
    expect(error.httpStatus).toBe(422);
    expect(error.message).toContain("Name is too long");
    expect(body.state.pulled).toBeLessThanOrEqual(MAX_ERROR_BODY_BYTES + MiB);
    expect(body.state.cancelled).toBe(true);
  });

  it("declared past the limit is still read to its prefix", async () => {
    const body = generated(JSON.stringify({ error: "gone" }), 200 * MiB);
    const client = createFizzyClient({
      accessToken: "t", baseUrl: BASE_URL,
      fetch: async () => answer(body.stream, 404, { "Content-Length": String(200 * MiB) }),
    });
    const error = await rejection(client.boards.get("1"));
    expect(error.code).toBe("not_found");
    expect(error.httpStatus).toBe(404);
    expect(body.state.pulled).toBeLessThanOrEqual(MAX_ERROR_BODY_BYTES + MiB);
  });

  it("that fills the limit exactly and then stalls ends there, and keeps its status's mapping", async () => {
    // Exactly MAX_ERROR_BODY_BYTES, then nothing more: the server holds the
    // connection open. The read must end at the limit, not wait for a byte
    // that never comes.
    const head = new TextEncoder().encode(JSON.stringify({ error: "Name is too long" }));
    const chunk = new Uint8Array(MAX_ERROR_BODY_BYTES).fill(0x20);
    chunk.set(head);
    const state = { cancelled: false };
    let sent = false;
    const stream = new ReadableStream<Uint8Array>({
      pull(controller) {
        if (sent) return new Promise<void>(() => {});
        sent = true;
        controller.enqueue(chunk);
      },
      cancel() { state.cancelled = true; },
    }, { highWaterMark: 0 });
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: async () => answer(stream, 422) });
    const error = await rejection(client.boards.update("1", { name: "x" } as never));
    expect(error.code).toBe("validation");
    expect(error.httpStatus).toBe(422);
    expect(error.message).toContain("Name is too long");
    expect(state.cancelled).toBe(true);
  }, 3000);

  it("handed to errorFromResponse is read to its prefix", async () => {
    const body = generated(JSON.stringify({ error: "slow down" }), 200 * MiB);
    const error = await errorFromResponse(answer(body.stream, 429, { "Retry-After": "5" }));
    expect(error.code).toBe("rate_limit");
    expect(error.message).toBe("slow down");
    expect(error.retryAfter).toBe(5);
    expect(body.state.pulled).toBeLessThanOrEqual(MAX_ERROR_BODY_BYTES + MiB);
    expect(body.state.cancelled).toBe(true);
  });
});

describe("a bodyless answer", () => {
  // A HEAD's Content-Length describes the GET's body, and a 304's the stored
  // one: neither is a body coming, so neither is refused or rewritten.
  for (const [what, status] of [["a HEAD's 200", 200], ["a 304", 304]] as const) {
    it(`${what} declaring a length past the limit passes as it is`, async () => {
      const { limitResponseBody } = await import("../src/body-limit.js");
      const declared = String(MAX_RESPONSE_BODY_BYTES + 1);
      const response = new Response(null, { status, headers: { "Content-Length": declared } });
      const limited = limitResponseBody(response);
      expect(limited.status).toBe(status);
      expect(limited.headers.get("Content-Length")).toBe(declared);
    });
  }
});
