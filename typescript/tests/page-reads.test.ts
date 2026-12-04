/**
 * Single-page reads (README "Single-page reads"): the page siblings of
 * Link-paginated operations, exercised on boards.listPage (no parameters) and
 * cards.listPage / cards.listColumnCardsPage (filters, path parameters).
 */
import { describe, it, expect, beforeAll, afterAll, afterEach, beforeEach } from "vitest";
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";
import { createFizzyClient, ETagCache, FizzyError, type FizzyClient, type FizzyHooks, type Page } from "../src/index.js";
import { BoardsService } from "../src/generated/services/boards.js";
const ORIGIN = "https://fizzy.example.test";
const BASE_URL = `${ORIGIN}/999`;
const EVIL_ORIGIN = "https://evil.example.test";

const board = (id: number) => ({
  id: String(id),
  name: `Board ${id}`,
  all_access: true,
  created_at: "2026-01-01T00:00:00Z",
  url: `${BASE_URL}/boards/${id}`,
});

interface Seen {
  url: string;
  authorization: string | null;
  ifNoneMatch: string | null;
}

const server = setupServer();
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

/**
 * Serves `responses` in order on every request to the API origin, and records
 * every request to it and to the foreign origin (which answers with a 500).
 */
function serve(responses: Array<() => Response>): Seen[] {
  const seen: Seen[] = [];
  const record = (request: Request) =>
    seen.push({
      url: request.url,
      authorization: request.headers.get("Authorization"),
      ifNoneMatch: request.headers.get("If-None-Match"),
    });
  server.use(
    http.all(`${ORIGIN}/*`, ({ request }) => {
      record(request);
      const next = responses[seen.length - 1];
      return next ? next() : HttpResponse.json({ error: "unexpected request" }, { status: 500 });
    }),
    http.all(`${EVIL_ORIGIN}/*`, ({ request }) => {
      record(request);
      return HttpResponse.json({ error: "foreign origin" }, { status: 500 });
    }),
  );
  return seen;
}

async function refusal(promise: Promise<unknown>): Promise<FizzyError> {
  const err = await promise.then(
    () => undefined,
    (e: unknown) => e,
  );
  expect(err).toBeInstanceOf(FizzyError);
  return err as FizzyError;
}

describe("boards.listPage", () => {
  let client: FizzyClient;

  beforeEach(() => {
    client = createFizzyClient({ accessToken: "test-token", baseUrl: BASE_URL, enableRetry: false });
  });

  it("reads one page and returns its continuation, with no total count", async () => {
    const seen = serve([
      () => HttpResponse.json([board(1), board(2)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } }),
      () => HttpResponse.json([board(3)]),
    ]);

    const page = await client.boards.listPage();

    expect(seen).toHaveLength(1);
    expect(seen[0]!.url).toBe(`${BASE_URL}/boards.json`);
    expect(page.items.map((b) => b.id)).toEqual(["1", "2"]);
    expect(page.next).toBe(`${BASE_URL}/boards.json?page=2`);
    expect(page.hasNext).toBe(true);
    expect(page.totalCount).toBeNull();
  });

  it("is a frozen value, items included", async () => {
    serve([() => HttpResponse.json([board(1)])]);

    const page: Page<unknown> = await client.boards.listPage();

    expect(Object.isFrozen(page)).toBe(true);
    expect(Object.isFrozen(page.items)).toBe(true);
  });

  it.each([
    ["42", 42],
    [" 7 ", 7],
    ["0", 0],
    ["-1", null],
    ["4.5", null],
    ["12abc", null],
    ["", null],
  ])("reports X-Total-Count %j as %j", async (header, expected) => {
    serve([() => HttpResponse.json([board(1)], { headers: { "X-Total-Count": header } })]);

    const page = await client.boards.listPage();

    expect(page.totalCount).toBe(expected);
  });

  it("reports the last page with no continuation", async () => {
    serve([() => HttpResponse.json([board(1)])]);

    const page = await client.boards.listPage();

    expect(page.items).toHaveLength(1);
    expect(page.next).toBeNull();
    expect(page.hasNext).toBe(false);
  });

  it("resolves a relative next link against the URL the response answered", async () => {
    serve([() => HttpResponse.json([board(1)], { headers: { Link: `<boards.json?page=2>; rel="next"` } })]);

    const page = await client.boards.listPage();

    expect(page.next).toBe(`${BASE_URL}/boards.json?page=2`);
  });

  it("follows a continuation with exactly one authenticated request to that URL, hooked as the walk", async () => {
    const operations: string[] = [];
    const requests: string[] = [];
    const hooks: FizzyHooks = {
      onOperationStart: (info) => operations.push(info.operation),
      onRequestStart: (info) => requests.push(info.url),
    };
    client = createFizzyClient({ accessToken: "test-token", baseUrl: BASE_URL, enableRetry: false, hooks });
    const continuation = `${BASE_URL}/boards/archive.json?page=2&sort=name`;
    const seen = serve([() => HttpResponse.json([board(3)])]);

    const page = await client.boards.listPage({ continuation });

    expect(seen).toHaveLength(1);
    expect(seen[0]!.url).toBe(continuation);
    expect(seen[0]!.authorization).toBe("Bearer test-token");
    expect(operations).toEqual(["ListBoards"]);
    expect(requests).toEqual([continuation]);
    expect(page.items.map((b) => b.id)).toEqual(["3"]);
    expect(page.next).toBeNull();
  });

  it("round-trips the continuation through its string form", async () => {
    const seen = serve([
      () => HttpResponse.json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } }),
      () => HttpResponse.json([board(2)]),
    ]);

    const first = await client.boards.listPage();
    const stored = JSON.parse(JSON.stringify({ next: first.next })) as { next: string };
    const second = await client.boards.listPage({ continuation: stored.next });

    expect(seen.map((s) => s.url)).toEqual([`${BASE_URL}/boards.json`, `${BASE_URL}/boards.json?page=2`]);
    expect(second.items.map((b) => b.id)).toEqual(["2"]);
  });

  it("treats an empty continuation as the first page", async () => {
    const seen = serve([() => HttpResponse.json([board(1)])]);

    const page = await client.boards.listPage({ continuation: "" });

    expect(seen.map((s) => s.url)).toEqual([`${BASE_URL}/boards.json`]);
    expect(page.items).toHaveLength(1);
  });

  it("ignores an item cap passed from untyped code", async () => {
    serve([() => HttpResponse.json([board(1), board(2), board(3)])]);

    const page = await client.boards.listPage({ maxItems: 1 } as never);

    expect(page.items).toHaveLength(3);
  });

  it("refuses a cross-origin next link after its one request", async () => {
    const seen = serve([
      () => HttpResponse.json([board(1)], { headers: { Link: `<${EVIL_ORIGIN}/999/boards.json?page=2>; rel="next"` } }),
    ]);

    const err = await refusal(client.boards.listPage());

    expect(err.code).toBe("api_error");
    expect(err.message).toContain("different origin");
    expect(seen.map((s) => s.url)).toEqual([`${BASE_URL}/boards.json`]);
  });

  it("refuses a next link on the origin a redirect answered from", async () => {
    const seen: string[] = [];
    server.use(
      http.all(`${ORIGIN}/*`, ({ request }) => {
        seen.push(request.url);
        return new HttpResponse(null, { status: 302, headers: { Location: `${EVIL_ORIGIN}/999/boards.json` } });
      }),
      http.all(`${EVIL_ORIGIN}/*`, ({ request }) => {
        seen.push(request.url);
        return HttpResponse.json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } });
      }),
    );

    const err = await refusal(client.boards.listPage());

    expect(seen).toEqual([`${BASE_URL}/boards.json`, `${EVIL_ORIGIN}/999/boards.json`]);
    expect(err.code).toBe("api_error");
    expect(err.message).toContain(`${EVIL_ORIGIN}/999/boards.json?page=2`);
  });

  it.each([
    ["a cross-origin continuation", `${EVIL_ORIGIN}/999/boards.json?page=2`],
    ["a downgraded continuation", "http://fizzy.example.test/999/boards.json?page=2"],
    ["a continuation on another port", "https://fizzy.example.test:8443/999/boards.json?page=2"],
    ["a relative continuation", "/999/boards.json?page=2"],
    ["a continuation with no host", "mailto:someone@example.test"],
    ["an unparseable continuation", "not a url"],
  ])("refuses %s with a usage error before any request or hook", async (_label, continuation) => {
    const operations: string[] = [];
    const requests: string[] = [];
    client = createFizzyClient({
      accessToken: "test-token",
      baseUrl: BASE_URL,
      enableRetry: false,
      hooks: {
        onOperationStart: (info) => operations.push(info.operation),
        onRequestStart: (info) => requests.push(info.url),
      },
    });
    const seen = serve([() => HttpResponse.json([board(1)])]);

    const err = await refusal(client.boards.listPage({ continuation }));

    expect(err.code).toBe("usage");
    expect(seen).toHaveLength(0);
    expect(operations).toEqual([]);
    expect(requests).toEqual([]);
  });

  it.each([
    ["a continuation", { continuation: `${BASE_URL}/boards.json?page=2` }],
    ["the first page", undefined],
  ])("fails closed reading %s when the service has no configured base URL", async (_label, options) => {
    const seen = serve([() => HttpResponse.json([board(1)])]);
    const direct = new BoardsService(client.raw);

    const err = await refusal(direct.listPage(options));

    expect(err.code).toBe("usage");
    expect(seen).toHaveLength(0);
  });

  it("names only the origin of a refused cross-origin continuation", async () => {
    const err = await refusal(client.boards.listPage({ continuation: `${EVIL_ORIGIN}/999/boards.json?page=2&token=secret` }));

    expect(err.code).toBe("usage");
    expect(err.message).toContain(EVIL_ORIGIN);
    expect(err.message).not.toContain("token=secret");
    expect(err.message).not.toContain("/999/boards.json");
  });

  it("maps an error response through the operation's error mapping", async () => {
    serve([() => HttpResponse.json({ error: "Not found" }, { status: 404 })]);

    const err = await refusal(client.boards.listPage({ continuation: `${BASE_URL}/boards.json?page=9` }));

    expect(err.code).toBe("not_found");
  });

  it("retries a continuation as the walk's GET is retried", async () => {
    client = createFizzyClient({ accessToken: "test-token", baseUrl: BASE_URL, enableRetry: true });
    const continuation = `${BASE_URL}/boards.json?page=2`;
    const seen = serve([
      () => HttpResponse.json({ error: "slow down" }, { status: 429, headers: { "Retry-After": "0" } }),
      () => HttpResponse.json([board(2)]),
    ]);

    const page = await client.boards.listPage({ continuation });

    expect(seen.map((s) => s.url)).toEqual([continuation, continuation]);
    expect(page.items.map((b) => b.id)).toEqual(["2"]);
  });

  it.each([
    ["in place of sending it", "onRequest"],
    ["after it was answered", "onResponse"],
  ] as const)("resolves a relative next link on a response a middleware synthesized %s against the requested URL", async (_label, hook) => {
    const synthesized = () => {
      const response = new Response(JSON.stringify([board(1)]), {
        headers: { "Content-Type": "application/json", Link: `<?page=2>; rel="next"` },
      });
      expect(response.url).toBe("");
      return response;
    };
    client.raw.use(hook === "onRequest"
      ? { onRequest: () => synthesized() }
      : { onResponse: () => synthesized() });
    serve([() => HttpResponse.json([board(9)])]);

    const page = await client.boards.listPage();

    expect(page.items.map((b) => b.id)).toEqual(["1"]);
    expect(page.next).toBe(`${BASE_URL}/boards.json?page=2`);
  });

  it("retries a continuation with no route mapping under the continued operation's policy", async () => {
    client = createFizzyClient({ accessToken: "test-token", baseUrl: BASE_URL, enableRetry: true });
    const continuation = `${BASE_URL}/boards/archive.json?page=2`;
    const seen = serve([
      () => HttpResponse.json({ error: "boom" }, { status: 500 }),
      () => HttpResponse.json([board(2)]),
    ]);

    const page = await client.boards.listPage({ continuation });

    expect(seen.map((s) => s.url)).toEqual([continuation, continuation]);
    expect(page.items.map((b) => b.id)).toEqual(["2"]);
  });

  it("resolves a relative next link on a cached 304 against the URL it answered", async () => {
    client = createFizzyClient({ accessToken: "test-token", baseUrl: BASE_URL, enableRetry: false, enableCache: true });
    const link = { Link: `<boards.json?page=2>; rel="next"` };
    const seen = serve([
      () => HttpResponse.json([board(1)], { headers: { ETag: '"v1"', ...link } }),
      () => new HttpResponse(null, { status: 304, headers: { ETag: '"v1"', ...link } }),
    ]);

    await client.boards.listPage();
    const cached = await client.boards.listPage();

    expect(seen[1]!.ifNoneMatch).toBe('"v1"');
    expect(cached.items.map((b) => b.id)).toEqual(["1"]);
    expect(cached.next).toBe(`${BASE_URL}/boards.json?page=2`);
  });

  describe("on a cached 304", () => {
    const cachingClient = () =>
      createFizzyClient({ accessToken: "test-token", baseUrl: BASE_URL, enableRetry: false, enableCache: true });

    it("restores the cached Link and X-Total-Count when the 304 carries neither", async () => {
      client = cachingClient();
      const seen = serve([
        () =>
          HttpResponse.json([board(1)], {
            headers: { ETag: '"v1"', Link: `</999/boards.json?page=2>; rel="next"`, "X-Total-Count": "7" },
          }),
        () => new HttpResponse(null, { status: 304, headers: { ETag: '"v1"' } }),
      ]);

      await client.boards.listPage();
      const cached = await client.boards.listPage();

      expect(seen[1]!.ifNoneMatch).toBe('"v1"');
      expect(cached.items.map((b) => b.id)).toEqual(["1"]);
      expect(cached.next).toBe(`${BASE_URL}/boards.json?page=2`);
      expect(cached.totalCount).toBe(7);
    });

    it("prefers the 304's own Link and X-Total-Count, matched case-insensitively", async () => {
      client = cachingClient();
      serve([
        () =>
          HttpResponse.json([board(1)], {
            headers: { ETag: '"v1"', Link: `</999/boards.json?page=2>; rel="next"`, "X-Total-Count": "7" },
          }),
        () =>
          new HttpResponse(null, {
            status: 304,
            headers: { etag: '"v1"', link: `</999/boards.json?page=5>; rel="next"`, "x-total-count": "9" },
          }),
      ]);

      await client.boards.listPage();
      const cached = await client.boards.listPage();

      expect(cached.next).toBe(`${BASE_URL}/boards.json?page=5`);
      expect(cached.totalCount).toBe(9);
    });

    it("stores a 304's headers back, so a later bare 304 restores the latest continuation", async () => {
      client = cachingClient();
      const seen = serve([
        () => HttpResponse.json([board(1)], { headers: { ETag: '"v1"', Link: `</999/boards.json?page=2>; rel="next"` } }),
        () =>
          new HttpResponse(null, { status: 304, headers: { ETag: '"v2"', Link: `</999/boards.json?page=3>; rel="next"` } }),
        () => new HttpResponse(null, { status: 304 }),
      ]);

      await client.boards.listPage();
      const second = await client.boards.listPage();
      const third = await client.boards.listPage();

      expect(second.next).toBe(`${BASE_URL}/boards.json?page=3`);
      expect(seen[2]!.ifNoneMatch).toBe('"v2"');
      expect(third.items.map((b) => b.id)).toEqual(["1"]);
      expect(third.next).toBe(`${BASE_URL}/boards.json?page=3`);
      expect(third.totalCount).toBeNull();
    });
  });

  it("stops the walk at a next link on the origin a redirect answered from", async () => {
    const seen: string[] = [];
    server.use(
      http.all(`${ORIGIN}/*`, ({ request }) => {
        seen.push(request.url);
        return new HttpResponse(null, { status: 302, headers: { Location: `${EVIL_ORIGIN}/999/boards.json` } });
      }),
      http.all(`${EVIL_ORIGIN}/*`, ({ request }) => {
        seen.push(request.url);
        return HttpResponse.json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } });
      }),
    );

    const all = await client.boards.list();

    expect(seen).toEqual([`${BASE_URL}/boards.json`, `${EVIL_ORIGIN}/999/boards.json`]);
    expect(all.map((b) => b.id)).toEqual(["1"]);
    expect(all.meta.truncated).toBe(true);
  });

  it("leaves the walk following the same links and stopping at a cross-origin one", async () => {
    const seen = serve([
      () => HttpResponse.json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } }),
      () => HttpResponse.json([board(2)], { headers: { Link: `<${EVIL_ORIGIN}/999/boards.json?page=3>; rel="next"` } }),
    ]);

    const all = await client.boards.list();

    expect(all.map((b) => b.id)).toEqual(["1", "2"]);
    expect(all.meta.truncated).toBe(true);
    expect(seen.map((s) => s.url)).toEqual([`${BASE_URL}/boards.json`, `${BASE_URL}/boards.json?page=2`]);
  });
});

describe("cards page siblings", () => {
  let client: FizzyClient;

  beforeEach(() => {
    client = createFizzyClient({ accessToken: "test-token", baseUrl: BASE_URL, enableRetry: false });
  });

  it("builds the first request from path parameters", async () => {
    const seen = serve([() => HttpResponse.json([], { headers: { Link: `</999/boards/b1/columns/c1/cards.json?page=2>; rel="next"` } })]);

    const page = await client.cards.listColumnCardsPage("b1", "c1");

    expect(seen.map((s) => s.url)).toEqual([`${BASE_URL}/boards/b1/columns/c1/cards.json`]);
    expect(page.items).toEqual([]);
    expect(page.next).toBe(`${BASE_URL}/boards/b1/columns/c1/cards.json?page=2`);
  });

  it("sends filters on the first page and ignores them with a continuation", async () => {
    const seen = serve([() => HttpResponse.json([]), () => HttpResponse.json([])]);
    const continuation = `${BASE_URL}/cards.json?page=2&sorted_by=newest`;

    await client.cards.listPage({ sortedBy: "closed" });
    await client.cards.listPage({ sortedBy: "closed", continuation });

    expect(new URL(seen[0]!.url).searchParams.get("sorted_by")).toBe("closed");
    expect(seen[1]!.url).toBe(continuation);
  });
});

describe("ETagCache", () => {
  it("keeps getBody for existing callers, reading the same entry get returns", () => {
    const cache = new ETagCache();
    cache.set("k", '"v1"', "[1]", { link: '<https://x/2>; rel="next"' });
    expect(cache.getBody("k")).toBe("[1]");
    expect(cache.get("k")?.body).toBe("[1]");
    expect(cache.getBody("missing")).toBeUndefined();
  });
});
