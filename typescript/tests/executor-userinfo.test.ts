/**
 * A request URL carrying userinfo reaches the default executor (a wrapping
 * executor added it). It is refused as usage before the auth strategy runs or
 * anything is sent: building a Request from it would throw a TypeError quoting
 * the whole URL, password and query included, which reached the caller and the
 * hooks verbatim.
 */
import { inspect } from "node:util";
import { describe, expect, it } from "vitest";
import { createFizzyClient, defaultExecutor, FizzyError, type ExecutorRequest } from "../src/index.js";
import type { AuthStrategy } from "../src/auth-strategy.js";

const PASSWORD = "PASSWORDMARKER";
const QUERY = "QUERYMARKER";

function renderings(value: unknown): string {
  const parts: string[] = [];
  for (let e = value, depth = 0; e && depth < 8; e = (e as { cause?: unknown }).cause, depth++) {
    parts.push(String(e), inspect(e, { depth: Infinity, showHidden: true }));
    if (e instanceof Error) parts.push(e.message, e.stack ?? "");
  }
  return parts.join("\n");
}

function counting() {
  const counts = { auth: 0, fetch: 0 };
  const auth: AuthStrategy = { authenticate: async (headers) => { counts.auth++; headers.set("Authorization", "Bearer t"); } };
  const fetch = async () => { counts.fetch++; return new Response("{}", { headers: { "Content-Type": "application/json" } }); };
  return { counts, auth, fetch };
}

/** The request with synthetic userinfo and a query marker added to its URL. */
function withUserinfo(request: ExecutorRequest): ExecutorRequest {
  const url = new URL(request.url);
  url.username = "user";
  url.password = PASSWORD;
  url.searchParams.set("q", QUERY);
  return { ...request, url: url.href };
}

function plainRequest(url: string): ExecutorRequest {
  return {
    operation: { service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false },
    method: "GET",
    url,
    headers: new Headers({ Accept: "application/json" }),
    body: null,
    idempotent: true,
    retryPolicy: { maxAttempts: 1, baseDelayMs: 0, backoff: "constant", retryOn: [] },
    requestOptions: Object.freeze({}),
  } as unknown as ExecutorRequest;
}

describe("a request URL carrying userinfo, at the default executor", () => {
  for (const baseUrl of ["https://fizzy.example.test/999", "http://127.0.0.1:9/999", "http://localhost:9/999"]) {
    it(`is refused as usage before auth or the wire, called directly (${baseUrl})`, async () => {
      const { counts, auth, fetch } = counting();
      const execute = defaultExecutor({ auth, baseUrl, fetch });
      const url = new URL(`${baseUrl}/boards/1?q=${QUERY}`);
      url.username = "user";
      url.password = PASSWORD;

      const error = await execute(plainRequest(url.href)).then(() => null, (e: unknown) => e);

      expect(renderings(error)).not.toContain(PASSWORD);
      expect(renderings(error)).not.toContain(QUERY);
      expect(counts).toEqual({ auth: 0, fetch: 0 });
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("usage");
    });
  }

  it("is refused through a client whose executor adds it, with nothing secret in the error or the hooks", async () => {
    const baseUrl = "https://fizzy.example.test/999";
    const { counts, auth, fetch } = counting();
    const sdk = defaultExecutor({ auth, baseUrl, fetch });
    const seen: unknown[] = [];
    const client = createFizzyClient({
      baseUrl,
      executor: (request) => sdk(withUserinfo(request)),
      hooks: {
        onOperationStart: (info) => { seen.push(info); },
        onOperationEnd: (info, result) => { seen.push(info, result, result.error); },
        onRequestStart: (info) => { seen.push(info); },
        onRequestEnd: (info, result) => { seen.push(info, result, result.error); },
        onRetry: (info, attempt, error) => { seen.push(info, attempt, error); },
      },
    });

    const error = await client.boards.get("1").then(() => null, (e: unknown) => e);

    expect(seen.length).toBeGreaterThan(0);
    for (const value of [error, ...seen]) {
      expect(renderings(value)).not.toContain(PASSWORD);
      expect(renderings(value)).not.toContain(QUERY);
    }
    expect(counts).toEqual({ auth: 0, fetch: 0 });
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
  });
});
