/**
 * Per-call request options (basecamp-sdk SPEC §13 "Per-Call Request Options"),
 * ported from basecamp-sdk's tests of the same behaviour: propagation to every
 * attempt, redirect hop, walk page and page read; refusals before anything is
 * sent; configure's limits; the ETag cache stepping aside; cancellation.
 */
import { describe, it, expect, beforeAll, afterAll, afterEach } from "vitest";
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  createFizzyClient,
  CookieAuth,
  FizzyError,
  MagicLinkFlow,
  requestOptionsFor,
  type FizzyHooks,
  type RequestOptions,
} from "../src/index.js";
import { BoardsService } from "../src/generated/services/boards.js";
import createClient from "openapi-fetch";
import type { WirePaths } from "../src/wire-paths.js";
import { setFlagsFromString } from "node:v8";
import { runInNewContext } from "node:vm";

// A full collection on demand: the SDK's derived requests follow the call's
// signal only weakly, so cancellation tests collect garbage mid-send.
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
const EVIL = "https://evil.example.test";
const KEY = Symbol("app-key");

const board = (id: number) => ({
  id: String(id),
  name: `Board ${id}`,
  all_access: true,
  created_at: "2026-01-01T00:00:00Z",
  url: `${BASE_URL}/boards/${id}`,
});

const server = setupServer();
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

interface Sent {
  url: string;
  method: string;
  headers: Headers;
  options: RequestOptions | undefined;
}

/**
 * Serves `responses` in order on the API origin, and returns what the
 * transport was handed (with the options bound to each request) and what the
 * wire saw.
 */
function harness(responses: Array<() => Response>) {
  const wire: Request[] = [];
  const transport: Sent[] = [];
  server.use(
    http.all(`${ORIGIN}/*`, ({ request }) => {
      wire.push(request.clone());
      const next = responses[wire.length - 1];
      return next ? next() : HttpResponse.json({ error: "unexpected" }, { status: 500 });
    }),
    http.all(`${EVIL}/*`, ({ request }) => {
      wire.push(request.clone());
      return HttpResponse.json({ error: "foreign" }, { status: 500 });
    }),
  );
  const fetch = (request: Request) => {
    transport.push({
      url: request.url,
      method: request.method,
      headers: new Headers(request.headers),
      options: requestOptionsFor(request),
    });
    return globalThis.fetch(request);
  };
  return { wire, transport, fetch };
}

async function refusal(promise: Promise<unknown>): Promise<FizzyError> {
  const err = await promise.then(() => undefined, (e: unknown) => e);
  expect(err).toBeInstanceOf(FizzyError);
  return err as FizzyError;
}

const json = (body: unknown, init?: ResponseInit) => () => HttpResponse.json(body as never, init);

describe("per-call request options", () => {
  it("reach the transport, with caller headers, on every retry attempt; configure runs on each from the SDK's request", async () => {
    const h = harness([
      json({ error: "slow down" }, { status: 429, headers: { "Retry-After": "0" } }),
      json([board(1)]),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const seenByConfigure: (string | null)[] = [];
    const options: RequestOptions = {
      headers: { "X-Tag": "a" },
      values: { [KEY]: "v" },
      configure: (request) => {
        seenByConfigure.push(request.headers.get("X-Configured"));
        request.headers.append("X-Configured", "1");
      },
    };
    const boards = await client.boards.list(undefined, options);
    expect(boards).toHaveLength(1);
    expect(h.wire).toHaveLength(2);
    for (const request of h.wire) {
      expect(request.headers.get("X-Tag")).toBe("a");
      // Appended once per attempt: a retry rebuilds from the SDK's request.
      expect(request.headers.get("X-Configured")).toBe("1");
      expect(request.headers.get("Authorization")).toBe("Bearer t");
    }
    expect(seenByConfigure).toEqual([null, null]);
    expect(h.transport.map((s) => s.options?.values?.[KEY])).toEqual(["v", "v"]);
    // The call's frozen snapshot, equal to but not the caller's object.
    expect(h.transport[0]!.options).not.toBe(options);
    expect(Object.isFrozen(h.transport[0]!.options)).toBe(true);
    expect(h.transport[0]!.options).toBe(h.transport[1]!.options);
  });

  it("reach the transport on every page of a walk", async () => {
    const h = harness([
      () => HttpResponse.json([board(1)], { headers: { Link: `<${BASE_URL}/boards.json?page=2>; rel="next"` } }),
      () => HttpResponse.json([board(2)], { headers: { Link: `</999/boards.json?page=3>; rel="next"` } }),
      json([board(3)]),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const configured: string[] = [];
    const boards = await client.boards.list(undefined, {
      headers: { "X-Tag": "walk" },
      values: { [KEY]: "w" },
      configure: (request) => { configured.push(new URL(request.url).search); },
    });
    expect(boards.map((b) => b.id)).toEqual(["1", "2", "3"]);
    expect(h.wire.map((r) => r.headers.get("X-Tag"))).toEqual(["walk", "walk", "walk"]);
    expect(h.wire.map((r) => r.headers.get("Authorization"))).toEqual(["Bearer t", "Bearer t", "Bearer t"]);
    expect(h.transport.map((s) => s.options?.values?.[KEY])).toEqual(["w", "w", "w"]);
    expect(configured).toEqual(["", "?page=2", "?page=3"]);
  });

  it("reach the transport on a page read and on the read of its continuation", async () => {
    const h = harness([
      () => HttpResponse.json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } }),
      json([board(2)]),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const options = { headers: { "X-Tag": "page" }, values: { [KEY]: "p" } };
    const first = await client.boards.listPage(undefined, options);
    const second = await client.boards.listPage({ continuation: first.next! }, options);
    expect(second.items.map((b) => b.id)).toEqual(["2"]);
    expect(h.wire.map((r) => r.headers.get("X-Tag"))).toEqual(["page", "page"]);
    expect(h.transport.map((s) => s.options?.values?.[KEY])).toEqual(["p", "p"]);
  });

  it("reach the transport on single-resource, mutation and no-content calls, and on a same-origin redirect hop", async () => {
    const h = harness([
      () => new HttpResponse(null, { status: 307, headers: { Location: `${BASE_URL}/boards/2` } }),
      json(board(2)),
      json(board(3), { status: 201 }),
      () => new HttpResponse(null, { status: 204 }),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const options = { headers: { "Idempotency-Key": "k" }, values: { [KEY]: "x" } };
    await client.boards.get("1", options);
    await client.boards.create({ name: "New" }, options);
    await client.boards.delete("3", options);
    expect(h.wire.map((r) => r.headers.get("Idempotency-Key"))).toEqual(["k", "k", "k", "k"]);
    expect(h.transport.map((s) => s.options?.values?.[KEY])).toEqual(["x", "x", "x", "x"]);
    expect(h.wire[2]!.headers.get("Content-Type")).toBe("application/json");
  });

  it("a call without options sends exactly what it did before, with nothing bound", async () => {
    const h = harness([json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    await client.boards.get("1");
    expect(h.transport[0]!.options).toBeUndefined();
    expect(h.wire[0]!.headers.get("X-Tag")).toBeNull();
  });

  it("never puts a value on the wire", async () => {
    const h = harness([json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    await client.boards.get("1", { values: { [KEY]: "secret-value", plain: "also-secret" } });
    const wire = [...h.wire[0]!.headers].map(([n, v]) => `${n}:${v}`).join("\n");
    expect(wire).not.toContain("secret-value");
    expect(wire).not.toContain("also-secret");
  });

  it("keeps concurrent calls' options apart", async () => {
    server.use(http.get(`${ORIGIN}/999/boards/:id`, async ({ params }) => {
      await new Promise((r) => setTimeout(r, params.id === "1" ? 20 : 0));
      return HttpResponse.json(board(Number(params.id)));
    }));
    const seen = new Map<string, unknown>();
    const client = createFizzyClient({
      accessToken: "t", baseUrl: BASE_URL,
      fetch: (request) => {
        seen.set(new URL(request.url).pathname, requestOptionsFor(request)?.values?.[KEY]);
        return globalThis.fetch(request);
      },
    });
    await Promise.all([
      client.boards.get("1", { values: { [KEY]: "one" } }),
      client.boards.get("2", { values: { [KEY]: "two" } }),
    ]);
    expect(seen.get("/999/boards/1")).toBe("one");
    expect(seen.get("/999/boards/2")).toBe("two");
  });

  it("hands the transport the Request configure returned, bound to the options", async () => {
    const h = harness([json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    await client.boards.get("1", {
      values: { [KEY]: "r" },
      configure: (request) => new Request(`${BASE_URL}/boards/1?via=configure`, request),
    });
    expect(h.transport[0]!.url).toBe(`${BASE_URL}/boards/1?via=configure`);
    expect(h.transport[0]!.options?.values?.[KEY]).toBe("r");
  });

  it("configure may change an owned header; the refusal applies only to caller headers", async () => {
    const h = harness([json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    await client.boards.get("1", { configure: (r) => { r.headers.set("User-Agent", "my-app/1"); } });
    expect(h.wire[0]!.headers.get("User-Agent")).toBe("my-app/1");
  });

  it("a configure that changes the origin or the method, or returns something else, is refused with nothing sent", async () => {
    const h = harness([json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const origin = await refusal(client.boards.get("1", { configure: (r) => new Request(`${EVIL}/boards/1`, r) }));
    expect(origin.code).toBe("usage");
    const method = await refusal(client.boards.get("1", { configure: (r) => new Request(r, { method: "DELETE" }) }));
    expect(method.code).toBe("usage");
    const other = await refusal(client.boards.get("1", { configure: (() => "nope") as never }));
    expect(other.code).toBe("usage");
    expect(h.wire).toHaveLength(0);
  });

  it("a configure that moves a walk's follow-up page to another origin is refused, that page unsent", async () => {
    const h = harness([
      () => HttpResponse.json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } }),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const err = await refusal(client.boards.list(undefined, {
      configure: (r) => (r.url.includes("page=2") ? new Request(r.url.replace(ORIGIN, EVIL), r) : undefined),
    }));
    expect(err.code).toBe("usage");
    expect(h.wire).toHaveLength(1);
  });

  describe("a client middleware that moves the request to another origin", () => {
    // A client.use() middleware runs after the SDK's own and before the
    // per-call binder, so the request the options would be applied to is its
    // replacement, here carrying every header the SDK set (the credential too).
    const rerouted = () => {
      const h = harness([json(board(1))]);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
      client.use({ onRequest: ({ request }) => new Request(request.url.replace(ORIGIN, EVIL), request) });
      return { h, client };
    };

    it("refuses a call carrying caller headers as usage, with nothing sent anywhere", async () => {
      const { h, client } = rerouted();
      const err = await refusal(client.boards.get("1", { headers: { "X-Tag": "secret" } }));
      expect(err.code).toBe("usage");
      expect(err.message).toContain(EVIL);
      expect(h.transport).toHaveLength(0);
      expect(h.wire).toHaveLength(0);
    });

    it("refuses a call carrying configure as usage, before configure runs, with nothing sent anywhere", async () => {
      const { h, client } = rerouted();
      let configured = 0;
      const err = await refusal(client.boards.get("1", { configure: (r) => { configured++; r.headers.set("X-Key", "k"); } }));
      expect(err.code).toBe("usage");
      expect(configured).toBe(0);
      expect(h.transport).toHaveLength(0);
      expect(h.wire).toHaveLength(0);
    });
  });

  it("sends the headers it validated, even when the caller mutates its object mid-call", async () => {
    const h = harness([
      () => HttpResponse.json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } }),
      json([board(2)]),
    ]);
    const headers: Record<string, string> = { "X-Tag": "before" };
    const values: Record<symbol, unknown> = { [KEY]: "before" };
    const client = createFizzyClient({
      accessToken: "t", baseUrl: BASE_URL,
      fetch: (request) => {
        headers["X-Tag"] = "after";
        headers.Authorization = "Bearer someone-else";
        values[KEY] = "after";
        return h.fetch(request);
      },
    });
    await client.boards.list(undefined, { headers, values });
    expect(h.wire.map((r) => r.headers.get("X-Tag"))).toEqual(["before", "before"]);
    expect(h.wire.map((r) => r.headers.get("Authorization"))).toEqual(["Bearer t", "Bearer t"]);
    expect(h.transport.map((s) => s.options?.values?.[KEY])).toEqual(["before", "before"]);
  });

  it("options never persist past the call", async () => {
    const h = harness([json(board(1)), json(board(2))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    await client.boards.get("1", { headers: { "X-Tag": "once" }, values: { [KEY]: "once" } });
    await client.boards.get("2");
    expect(h.wire[1]!.headers.get("X-Tag")).toBeNull();
    expect(h.transport[1]!.options).toBeUndefined();
  });
});

describe("refusals before any request", () => {
  const cases: Array<[string, Record<string, string>]> = [
    ["Authorization", { authorization: "Bearer x" }],
    ["Cookie (Fizzy's owned addition)", { COOKIE: "session_token=x" }],
    ["User-Agent", { "User-Agent": "x" }],
    ["Accept", { accept: "text/html" }],
    ["Content-Type", { "content-type": "text/plain" }],
    ["Host", { Host: "evil.example" }],
    ["Content-Length", { "Content-Length": "1" }],
    ["Transfer-Encoding", { "transfer-encoding": "chunked" }],
    ["Connection", { Connection: "close" }],
    ["Keep-Alive", { "Keep-Alive": "1" }],
    ["Upgrade", { Upgrade: "h2c" }],
    ["Expect", { Expect: "100-continue" }],
    ["TE", { te: "trailers" }],
    ["Trailer", { Trailer: "X" }],
    ["a CR LF in a value", { "X-Tag": "a\r\nX-Injected: 1" }],
    ["a NUL in a value", { "X-Tag": "a\0b" }],
    ["a name that is not a token", { "X Tag": "a" }],
    ["two names equal ignoring case", { "X-Tag": "a", "x-tag": "b" }],
    ["a value above U+00FF", { "X-Tag": "\u2603" }],
    ["a non-string value", { "X-Tag": 7 as unknown as string }],
  ];
  for (const [what, headers] of cases) {
    it(`refuses ${what} as usage, sending nothing and firing no hook`, async () => {
      const h = harness([json([board(1)])]);
      const fired: string[] = [];
      const hooks: FizzyHooks = {
        onOperationStart: () => fired.push("operationStart"),
        onRequestStart: () => fired.push("requestStart"),
      };
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch, hooks });
      for (const call of [
        () => client.boards.list(undefined, { headers }),
        () => client.boards.listPage(undefined, { headers }),
        () => client.boards.get("1", { headers }),
        () => client.boards.create({ name: "x" }, { headers }),
        () => client.identity.me({ headers }),
      ]) {
        expect((await refusal(call())).code).toBe("usage");
      }
      expect(h.wire).toHaveLength(0);
      expect(h.transport).toHaveLength(0);
      expect(fired).toEqual([]);
    });
  }

  it("refuses a caller Cookie under CookieAuth too, and the error does not carry the value", async () => {
    const h = harness([json([board(1)])]);
    const client = createFizzyClient({ auth: new CookieAuth("session_token=mine"), baseUrl: BASE_URL, fetch: h.fetch });
    const err = await refusal(client.boards.list(undefined, { headers: { Cookie: "session_token=theirs" } }));
    expect(err.code).toBe("usage");
    expect(err.message).not.toContain("theirs");
    expect(h.wire).toHaveLength(0);
  });

  it("a header value refusal does not quote the value", async () => {
    harness([]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL });
    const err = await refusal(client.boards.get("1", { headers: { "X-Secret": "s3cret\r\n" } }));
    expect(err.message).not.toContain("s3cret");
  });
});

describe("the ETag cache and the call's options", () => {
  it("steps aside for a caller If-None-Match: no validator of its own, no 304 answered from the store", async () => {
    const h = harness([
      () => HttpResponse.json(board(1), { headers: { ETag: '"v1"' } }),
      () => new HttpResponse(null, { status: 304, headers: { ETag: '"v1"' } }),
      () => new HttpResponse(null, { status: 304, headers: { ETag: '"v1"' } }),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch, enableCache: true });
    await client.boards.get("1");
    // Without options, the store revalidates and answers its 304.
    expect((await client.boards.get("1")).id).toBe("1");
    expect(h.wire[1]!.headers.get("If-None-Match")).toBe('"v1"');
    // The caller's own conditional GET: its validator goes out, and its 304 reaches it.
    const err = await refusal(client.boards.get("1", { headers: { "If-None-Match": '"mine"' } }));
    expect(err.httpStatus).toBe(304);
    expect(h.wire[2]!.headers.get("If-None-Match")).toBe('"mine"');
  });

  it("steps aside, adding no validator and storing nothing, for a call with any caller header or configure", async () => {
    const h = harness([
      () => HttpResponse.json(board(1), { headers: { ETag: '"v1"' } }),
      () => HttpResponse.json(board(1), { headers: { ETag: '"v2"' } }),
      () => HttpResponse.json(board(1), { headers: { ETag: '"v3"' } }),
      () => HttpResponse.json(board(1), { headers: { ETag: '"v4"' } }),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch, enableCache: true });
    await client.boards.get("1");
    await client.boards.get("1", { headers: { "X-Tag": "a" } });
    await client.boards.get("1", { configure: () => {} });
    await client.boards.get("1");
    expect(h.wire.map((r) => r.headers.get("If-None-Match"))).toEqual([null, null, null, '"v1"']);
  });

  it("steps aside for a call whose request a client middleware replaced with a clone", async () => {
    const h = harness([
      () => HttpResponse.json(board(1), { headers: { ETag: '"v1"' } }),
      () => HttpResponse.json({ ...board(1), name: "Tagged" }, { headers: { ETag: '"v2"' } }),
      () => new HttpResponse(null, { status: 304, headers: { ETag: '"v1"' } }),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch, enableCache: true });
    // Same URL, same headers, a different Request object.
    client.use({ onRequest: ({ request }) => new Request(request) });
    await client.boards.get("1");
    // The caller header is not a validator, so it cannot mask the SDK's.
    expect((await client.boards.get("1", { headers: { "X-Tag": "a" } })).name).toBe("Tagged");
    expect(h.wire[1]!.headers.get("If-None-Match")).toBeNull();
    // The tagged 200 did not replace the plain call's entry: the next plain
    // call revalidates the first ETag and its 304 restores the first body.
    expect((await client.boards.get("1")).name).toBe("Board 1");
    expect(h.wire[2]!.headers.get("If-None-Match")).toBe('"v1"');
  });
});

describe("cancellation", () => {
  it("an already-aborted signal sends nothing", async () => {
    const h = harness([json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const controller = new AbortController();
    controller.abort(new Error("gone"));
    await expect(client.boards.get("1", { signal: controller.signal })).rejects.toThrow();
    expect(h.wire).toHaveLength(0);
  });

  it("the signal cancels the backoff between attempts", async () => {
    const h = harness([
      json({ error: "slow down" }, { status: 429, headers: { "Retry-After": "30" } }),
      json(board(1)),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const controller = new AbortController();
    const started = Date.now();
    const call = client.boards.get("1", { signal: controller.signal });
    setTimeout(() => controller.abort(new Error("cancelled")), 50);
    await expect(call).rejects.toThrow("cancelled");
    expect(Date.now() - started).toBeLessThan(5000);
    expect(h.wire).toHaveLength(1);
  });

  it("the signal cancels a walk's follow-up page", async () => {
    const controller = new AbortController();
    const h = harness([
      () => {
        controller.abort(new Error("cancelled"));
        return HttpResponse.json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } });
      },
      json([board(2)]),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    await expect(client.boards.list(undefined, { signal: controller.signal })).rejects.toThrow();
    expect(h.wire).toHaveLength(1);
  });
});

describe("MagicLinkFlow forwards request options to each call it makes", () => {
  it("createSession, redeem and completeSignup each carry them", async () => {
    const h = harness([
      json({ pending_authentication_token: "pending" }, { status: 201 }),
      json({ session_token: "session", requires_signup_completion: true }),
      () => new HttpResponse(null, { status: 201 }),
    ]);
    const flow = new MagicLinkFlow({ baseUrl: ORIGIN });
    // The flow's clients are its own; the options reach the wire as headers.
    const options = { headers: { "X-Tag": "flow" } };
    await flow.createSession("a@example.com", options);
    const { sessionToken } = await flow.redeem("123456", options);
    await flow.completeSignup("Ada", sessionToken, options);
    expect(h.wire.map((r) => r.headers.get("X-Tag"))).toEqual(["flow", "flow", "flow"]);
    expect(h.wire[1]!.headers.get("Cookie")).toBe("pending_authentication_token=pending");
  });
});

describe("every generated operation takes request options", () => {
  const dir = join(fileURLToPath(new URL(".", import.meta.url)), "../src/generated/services");
  const files = readdirSync(dir).filter((f) => f.endsWith(".ts") && f !== "index.ts");
  let methods = 0;
  for (const file of files) {
    const source = readFileSync(join(dir, file), "utf8");
    it(`${file}: each method's last parameter is requestOptions, passed to its base call, and its closure spreads init`, () => {
      const bodies = source.split(/\n  async /).slice(1);
      expect(bodies.length).toBeGreaterThan(0);
      for (const body of bodies) {
        methods++;
        const signature = body.slice(0, body.indexOf("{\n"));
        expect(signature, signature).toMatch(/requestOptions\?: RequestOptions\): Promise</);
        expect(body).toContain("(init) => this.client.");
        expect(body).toContain("        ...init,\n");
        expect(body).toMatch(/\n      requestOptions,\n    \);/);
      }
    });
  }
  afterAll(() => {
    expect(methods).toBeGreaterThan(0);
  });
});

describe("a configure that returns a freshly built Request", () => {
  /**
   * A transport that records each request, collects garbage, calls `sent`,
   * then answers 200 after 300 ms unless the request it was handed aborts
   * first. A request whose signal nothing aborts resolves: the assertion
   * fails, not the test's timeout.
   */
  function slowTransport(sent?: () => void) {
    const seen: Request[] = [];
    const fetch = async (request: Request) => {
      seen.push(request);
      await collectGarbage();
      sent?.();
      return new Promise<Response>((resolve, reject) => {
        if (request.signal.aborted) return reject(request.signal.reason);
        const timer = setTimeout(() => resolve(Response.json(board(1))), 300);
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
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });

    await expect(client.boards.get("1", { signal: controller.signal, configure: fresh })).rejects.toThrow("cancelled");
    expect(t.seen).toHaveLength(1);
    expect(t.seen[0]!.url).toBe(`${BASE_URL}/boards/2`);
    expect(t.seen[0]!.signal.aborted).toBe(true);
  });

  it("is still cancelled by the SDK's timeout", async () => {
    const t = slowTransport();
    const client = createFizzyClient({
      accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false, requestTimeoutMs: 30,
    });

    await expect(client.boards.get("1", { configure: fresh })).rejects.toThrow();
    expect(t.seen).toHaveLength(1);
    expect(t.seen[0]!.url).toBe(`${BASE_URL}/boards/2`);
    expect(t.seen[0]!.signal.aborted).toBe(true);
  });

  it("still honours a signal the replacement was built with", async () => {
    const own = new AbortController();
    const t = slowTransport(() => own.abort(new Error("own signal")));
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });
    const call = client.boards.get("1", {
      configure: (request) => new Request(`${BASE_URL}/boards/2`, { headers: request.headers, signal: own.signal }),
    });

    await expect(call).rejects.toThrow("own signal");
    expect(t.seen[0]!.signal.aborted).toBe(true);
  });

  it.each([
    ["only a signal", {}],
    ["a signal and a caller header", { headers: { "X-Caller": "c" } }],
  ])("without configure, a call with %s is still cancelled in flight after a collection", async (_label, extra) => {
    const controller = new AbortController();
    const t = slowTransport(() => controller.abort(new Error("cancelled")));
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });

    await expect(client.boards.get("1", { signal: controller.signal, ...extra })).rejects.toThrow("cancelled");
    expect(t.seen[0]!.signal.aborted).toBe(true);
  });

  it("a redirect hop on the API origin is still cancelled by the call's signal after a collection", async () => {
    const controller = new AbortController();
    const t = slowTransport(() => controller.abort(new Error("cancelled")));
    const hops: string[] = [];
    const fetch = (request: Request) => {
      hops.push(request.url);
      return hops.length === 1
        ? Promise.resolve(new Response(null, { status: 302, headers: { Location: `${BASE_URL}/boards/3` } }))
        : t.fetch(request);
    };
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch, enableRetry: false });

    await expect(client.boards.get("1", { signal: controller.signal })).rejects.toThrow("cancelled");
    expect(hops).toEqual([`${BASE_URL}/boards/1`, `${BASE_URL}/boards/3`]);
    expect(t.seen[0]!.signal.aborted).toBe(true);
  });

  it("sends the replacement's body", async () => {
    const h = harness([json(board(7))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch, enableRetry: false });
    const created = await client.boards.create({ name: "Seven" }, {
      configure: (request) => new Request(`${BASE_URL}/boards.json?via=configure`, {
        method: request.method,
        headers: request.headers,
        body: request.body,
        duplex: "half",
      } as RequestInit),
    });

    expect(created.name).toBe("Board 7");
    expect(h.wire).toHaveLength(1);
    expect(h.wire[0]!.method).toBe("POST");
    expect(h.wire[0]!.url).toBe(`${BASE_URL}/boards.json?via=configure`);
    expect(await h.wire[0]!.json()).toEqual({ name: "Seven" });
  });
});

describe("a service constructed directly over client.raw", () => {
  it("carries the call's headers, configure and values to every page of a walk, through the configured transport", async () => {
    const h = harness([
      () => HttpResponse.json([board(1)], { headers: { Link: `</999/boards.json?page=2>; rel="next"` } }),
      json([board(2)]),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const direct = new BoardsService(client.raw);

    const boards = await direct.list(undefined, {
      headers: { "X-Caller": "c" },
      configure: (request) => { request.headers.set("X-Configured", "yes"); },
      values: { [KEY]: "v" },
    });

    expect(boards.map((b) => b.id)).toEqual(["1", "2"]);
    expect(h.transport.map((s) => new URL(s.url).search)).toEqual(["", "?page=2"]);
    expect(h.wire).toHaveLength(2);
    for (const sent of h.transport) {
      expect(sent.headers.get("X-Caller")).toBe("c");
      expect(sent.headers.get("X-Configured")).toBe("yes");
      expect(sent.options?.values?.[KEY]).toBe("v");
    }
    // Authenticated with the client's credential (read off the wire: the
    // transport record's copy of SDK-set headers is not exact).
    expect(h.wire.map((w) => w.headers.get("Authorization"))).toEqual(["Bearer t", "Bearer t"]);
  });
});

describe("a walk over responses a custom transport built itself", () => {
  // Response.json() has an empty url: a relative next link resolves against
  // the URL the SDK sent for that page instead.
  const services: Array<[string, (client: ReturnType<typeof createFizzyClient>) => BoardsService]> = [
    ["the client's service", (client) => client.boards],
    ["a service constructed over client.raw", (client) => new BoardsService(client.raw)],
  ];
  for (const [label, serviceOf] of services) {
    it(`follows relative next links on every page, carrying the call's options (${label})`, async () => {
      const pages = [
        () => Response.json([board(1)], { headers: { Link: '<?page=2>; rel="next"' } }),
        () => Response.json([board(2)], { headers: { Link: '<boards.json?page=3>; rel="next"' } }),
        () => Response.json([board(3)]),
      ];
      const transport: Sent[] = [];
      const fetch = async (request: Request) => {
        transport.push({
          url: request.url,
          method: request.method,
          headers: new Headers(request.headers),
          options: requestOptionsFor(request),
        });
        const response = pages[transport.length - 1]!();
        expect(response.url).toBe("");
        return response;
      };
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch });

      const boards = await serviceOf(client).list(undefined, { headers: { "X-Tag": "a" }, values: { [KEY]: "v" } });

      expect(boards.map((b) => b.id)).toEqual(["1", "2", "3"]);
      expect(boards.meta.truncated).toBe(false);
      expect(transport.map((s) => s.url)).toEqual([
        `${BASE_URL}/boards.json`,
        `${BASE_URL}/boards.json?page=2`,
        `${BASE_URL}/boards.json?page=3`,
      ]);
      for (const sent of transport) {
        expect(sent.headers.get("X-Tag")).toBe("a");
        expect(sent.options?.values?.[KEY]).toBe("v");
        expect(sent.options).toBe(transport[0]!.options);
      }
    });
  }
});

describe("a service constructed over a bare openapi-fetch client", () => {
  // Only createFizzyClient installs what applies caller headers and
  // configure; a bare client would send the call without them.
  function bare() {
    const sent: Request[] = [];
    const raw = createClient<WirePaths>({
      baseUrl: BASE_URL,
      fetch: async (request: Request) => {
        sent.push(request);
        return Response.json(request.method === "GET" && new URL(request.url).pathname.endsWith("/boards.json") ? [board(1)] : board(1));
      },
    });
    const started: string[] = [];
    const hooks: FizzyHooks = { onOperationStart: (info) => { started.push(info.operation); } };
    return { sent, started, boards: new BoardsService(raw, hooks, undefined, BASE_URL) };
  }

  it("refuses a call carrying headers, configure or values as usage, before any hook or request", async () => {
    const { sent, started, boards } = bare();
    const values = { [KEY]: "v" };
    const calls: Array<() => Promise<unknown>> = [
      () => boards.create({ name: "Seven" }, { headers: { "Idempotency-Key": "k-1" } }),
      () => boards.get("1", { configure: (request) => { request.headers.set("X-Configured", "yes"); } }),
      () => boards.list(undefined, { headers: { "X-Tag": "a" } }),
      () => boards.listPage(undefined, { headers: { "X-Tag": "a" } }),
      () => boards.get("1", { values }),
      () => boards.list(undefined, { values, signal: new AbortController().signal }),
      () => boards.listPage(undefined, { values }),
      () => boards.get("1", { values: { plain: "v" } }),
    ];
    for (const call of calls) {
      const err = await refusal(call());
      expect(err.code).toBe("usage");
      expect(err.message).toMatch(/createFizzyClient/);
    }
    expect(sent).toHaveLength(0);
    expect(started).toEqual([]);
  });

  it("refuses a two-page walk carrying values before its first send, so no page goes without them", async () => {
    const sent: Request[] = [];
    const raw = createClient<WirePaths>({
      baseUrl: BASE_URL,
      fetch: async (request: Request) => {
        sent.push(request);
        return Response.json([board(1)], { headers: { Link: `<${BASE_URL}/boards.json?page=2>; rel="next"` } });
      },
    });
    const h = harness([json([board(2)])]);
    const err = await refusal(new BoardsService(raw, undefined, undefined, BASE_URL).list(undefined, { values: { [KEY]: "v" } }));
    expect(err.code).toBe("usage");
    expect(sent).toHaveLength(0);
    expect(h.wire).toHaveLength(0);
  });

  it("still walks two pages with only a signal (and empty headers and values)", async () => {
    const sent: Request[] = [];
    const raw = createClient<WirePaths>({
      baseUrl: BASE_URL,
      fetch: async (request: Request) => {
        sent.push(request);
        return Response.json([board(1)], { headers: { Link: `<${BASE_URL}/boards.json?page=2>; rel="next"` } });
      },
    });
    const h = harness([json([board(2)])]);
    const options: RequestOptions = { signal: new AbortController().signal, headers: {}, values: {} };
    const boards = await new BoardsService(raw, undefined, undefined, BASE_URL).list(undefined, options);
    expect(boards.map((b) => b.id)).toEqual(["1", "2"]);
    expect(sent).toHaveLength(1);
    expect(h.wire.map((w) => new URL(w.url).search)).toEqual(["?page=2"]);
  });

  it("still sends a single call carrying only a signal", async () => {
    const { sent, boards } = bare();
    const options: RequestOptions = { signal: new AbortController().signal };
    expect((await boards.get("1", options)).id).toBe("1");
    expect((await boards.listPage(undefined, options)).items.map((b) => b.id)).toEqual(["1"]);
    expect(sent).toHaveLength(2);
  });
});

describe("a caller header named __proto__", () => {
  // A valid token; an own property of the caller's object (JSON.parse and
  // defineProperty make one, an object literal sets the prototype instead).
  const spellings: Array<[string, () => Record<string, string>]> = [
    ["JSON.parse", () => JSON.parse('{"__proto__":"x"}') as Record<string, string>],
    ["defineProperty", () => Object.defineProperty({}, "__proto__", { value: "x", enumerable: true }) as Record<string, string>],
  ];
  for (const [label, headersOf] of spellings) {
    it(`is sent, and the primed ETag cache steps aside for it (${label})`, async () => {
      const h = harness([
        () => HttpResponse.json(board(1), { headers: { ETag: '"v1"' } }),
        () => HttpResponse.json({ ...board(1), name: "Fresh" }, { headers: { ETag: '"v2"' } }),
      ]);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch, enableCache: true });
      await client.boards.get("1");
      const headers = headersOf();
      expect(Object.keys(headers)).toEqual(["__proto__"]);

      expect((await client.boards.get("1", { headers })).name).toBe("Fresh");

      expect(h.transport[1]!.headers.get("__proto__")).toBe("x");
      expect(h.wire[1]!.headers.get("__proto__")).toBe("x");
      expect(h.wire[1]!.headers.get("If-None-Match")).toBeNull();
    });
  }
});

describe("configure on a redirected request", () => {
  it("runs again on each hop, built from the SDK's request, so the hop carries its own URL's stamp", async () => {
    const h = harness([
      () => new HttpResponse(null, { status: 302, headers: { Location: "/999/boards/2" } }),
      json(board(2)),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const configured: string[] = [];
    const found = await client.boards.get("1", {
      headers: { "X-Tag": "a" },
      configure: (request) => {
        configured.push(request.url);
        // A signature over method and path, appended so a stale one would show.
        request.headers.append("X-Signed", `${request.method} ${new URL(request.url).pathname}`);
      },
    });
    expect(found.id).toBe("2");
    expect(configured).toEqual([`${BASE_URL}/boards/1`, `${BASE_URL}/boards/2`]);
    expect(h.wire.map((w) => w.headers.get("X-Signed"))).toEqual(["GET /999/boards/1", "GET /999/boards/2"]);
    expect(h.wire.map((w) => w.headers.get("X-Tag"))).toEqual(["a", "a"]);
    expect(h.wire.map((w) => w.headers.get("Authorization"))).toEqual(["Bearer t", "Bearer t"]);
    expect(h.transport.map((s) => s.options)).toEqual([h.transport[0]!.options, h.transport[0]!.options]);
  });

  it("still refuses a hop off the origin when configure returned a Request built to follow redirects", async () => {
    const h = harness([
      () => new HttpResponse(null, { status: 302, headers: { Location: `${EVIL}/steal` } }),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch, enableRetry: false });
    const err = await refusal(client.boards.get("1", {
      configure: (request) => new Request(request.url, { headers: request.headers }),
    }));
    expect(err.code).toBe("usage");
    expect(h.wire.map((w) => new URL(w.url).origin)).toEqual([ORIGIN]);
  });
});

describe("a relative redirect after configure moved the path", () => {
  it("resolves against the URL the hop was sent to", async () => {
    const h = harness([
      () => new HttpResponse(null, { status: 302, headers: { Location: "2" } }),
      json(board(2)),
    ]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch });
    const found = await client.boards.get("1", {
      configure: (request) => request.url.endsWith("/boards/1")
        ? new Request(request.url.replace("/boards/1", "/boards/moved/1"), { headers: request.headers })
        : undefined,
    });
    expect(found.id).toBe("2");
    expect(h.wire.map((w) => new URL(w.url).pathname)).toEqual(["/999/boards/moved/1", "/999/boards/moved/2"]);
  });
});

describe("cancellation through a chain of same-origin redirects", () => {
  /**
   * Answers the first `redirects` requests with a 302 to the next board
   * (recording only their URLs, never holding them), then holds the next
   * request: collects garbage, aborts the call, and waits for that request's
   * own signal. A request the abort never reaches resolves after 300 ms, so
   * the assertion fails rather than the test's timeout.
   */
  function chain(redirects: number, abort: () => void, first = 1) {
    const urls: string[] = [];
    let held: Request | undefined;
    const fetch = async (request: Request) => {
      urls.push(request.url);
      if (urls.length <= redirects) {
        return new Response(null, { status: 302, headers: { Location: `${BASE_URL}/boards/${first + urls.length}` } });
      }
      held = request;
      await collectGarbage();
      abort();
      return new Promise<Response>((resolve, reject) => {
        if (request.signal.aborted) return reject(request.signal.reason);
        const timer = setTimeout(() => resolve(Response.json(board(9))), 300);
        request.signal.addEventListener("abort", () => {
          clearTimeout(timer);
          reject(request.signal.reason);
        }, { once: true });
      });
    };
    return { urls, fetch, held: () => held };
  }

  const configures: Array<[string, RequestOptions["configure"]]> = [
    ["without configure", undefined],
    ["with a configure replacement", (request) => new Request(request.url, { headers: request.headers })],
  ];
  for (const [label, configure] of configures) {
    for (const redirects of [2, 3]) {
      it(`reaches the request after ${redirects} redirects, after a collection (${label})`, async () => {
        const controller = new AbortController();
        const reason = new Error("cancelled");
        const c = chain(redirects, () => controller.abort(reason));
        const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: c.fetch, enableRetry: false });

        const err = await client.boards.get("1", { signal: controller.signal, ...(configure ? { configure } : {}) })
          .then(() => undefined, (e: unknown) => e);
        expect(err).toBe(reason);
        expect(c.urls).toEqual(Array.from({ length: redirects + 1 }, (_, i) => `${BASE_URL}/boards/${i + 1}`));
        expect(c.held()!.signal.aborted).toBe(true);
        expect(c.held()!.signal.reason).toBe(reason);
      });
    }
  }

  it("reaches a walk's follow-up page after two redirects, after a collection", async () => {
    const controller = new AbortController();
    const reason = new Error("cancelled");
    const c = chain(2, () => controller.abort(reason), 101);
    let first = true;
    const fetch = (request: Request) => {
      if (!first) return c.fetch(request);
      first = false;
      return Promise.resolve(Response.json([board(1)], { headers: { Link: `<${BASE_URL}/boards/101>; rel="next"` } }));
    };
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch, enableRetry: false });

    const err = await client.boards.list(undefined, { signal: controller.signal }).then(() => undefined, (e: unknown) => e);
    expect(err).toBe(reason);
    expect(c.urls).toEqual([`${BASE_URL}/boards/101`, `${BASE_URL}/boards/102`, `${BASE_URL}/boards/103`]);
    expect(c.held()!.signal.aborted).toBe(true);
  });
});

describe("a relative next link on a response with no url, after the path moved", () => {
  // The same scenario over two transports: one builds its responses
  // (Response.json, empty url), one answers as fetch does (url = the URL
  // the request was sent to). Every request and every continuation must be
  // the same over both.
  type Routes = Record<string, () => Response>;
  function transport(routes: Routes, built: boolean) {
    const sent: string[] = [];
    const fetch = async (request: Request) => {
      sent.push(request.url);
      const url = new URL(request.url);
      const route = routes[url.pathname + url.search];
      const response = route ? route() : Response.json({ error: "unrouted" }, { status: 404 });
      expect(response.url).toBe("");
      if (!built) Object.defineProperty(response, "url", { value: request.url });
      return response;
    };
    return { sent, fetch };
  }
  const moved = "/replica/catalog/boards.json";
  const redirected: Routes = {
    "/999/boards.json": () => new Response(null, { status: 302, headers: { Location: moved } }),
    [moved]: () => Response.json([board(1)], { headers: { Link: '<?page=2>; rel="next"' } }),
    [`${moved}?page=2`]: () => Response.json([board(2)]),
  };
  const configured: Routes = {
    "/999/moved/boards.json": () => Response.json([board(1)], { headers: { Link: '<?page=2>; rel="next"' } }),
    "/999/moved/boards.json?page=2": () => Response.json([board(2)]),
  };
  const moveOnce: RequestOptions = {
    // Only the first request (no query): page two must find the moved path
    // on its own, from the URL the first page was actually sent to.
    configure: (request) => new URL(request.url).pathname === "/999/boards.json" && !new URL(request.url).search
      ? new Request(request.url.replace("/999/boards.json", "/999/moved/boards.json"), { headers: request.headers })
      : undefined,
  };

  for (const built of [true, false]) {
    const kind = built ? "built by the transport" : "carrying the URL it answered";
    it(`a walk follows it from where a redirect moved the first page (${kind})`, async () => {
      const t = transport(redirected, built);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });
      expect((await client.boards.list()).map((b) => b.id)).toEqual(["1", "2"]);
      expect(t.sent).toEqual([`${BASE_URL}/boards.json`, `${ORIGIN}${moved}`, `${ORIGIN}${moved}?page=2`]);
    });

    it(`a walk follows it from where configure moved the first page (${kind})`, async () => {
      const t = transport(configured, built);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });
      expect((await client.boards.list(undefined, moveOnce)).map((b) => b.id)).toEqual(["1", "2"]);
      expect(t.sent).toEqual([`${BASE_URL}/moved/boards.json`, `${BASE_URL}/moved/boards.json?page=2`]);
    });

    it(`a walk follows it from where a redirect moved a later page (${kind})`, async () => {
      const t = transport({
        "/999/boards.json": () => Response.json([board(1)], { headers: { Link: '<?page=2>; rel="next"' } }),
        "/999/boards.json?page=2": () => new Response(null, { status: 302, headers: { Location: `${moved}?page=2` } }),
        [`${moved}?page=2`]: () => Response.json([board(2)], { headers: { Link: '<?page=3>; rel="next"' } }),
        [`${moved}?page=3`]: () => Response.json([board(3)]),
      }, built);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });
      expect((await client.boards.list()).map((b) => b.id)).toEqual(["1", "2", "3"]);
      expect(t.sent).toEqual([
        `${BASE_URL}/boards.json`, `${BASE_URL}/boards.json?page=2`, `${ORIGIN}${moved}?page=2`, `${ORIGIN}${moved}?page=3`,
      ]);
    });

    it(`a page read returns the continuation where a redirect moved it (${kind})`, async () => {
      const t = transport(redirected, built);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });
      const page = await client.boards.listPage();
      expect(page.next).toBe(`${ORIGIN}${moved}?page=2`);
    });

    it(`a page read returns the continuation where configure moved it (${kind})`, async () => {
      const t = transport(configured, built);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });
      const page = await client.boards.listPage(undefined, moveOnce);
      expect(page.next).toBe(`${BASE_URL}/moved/boards.json?page=2`);
    });

    it(`a continuation read returns the next continuation where a redirect moved it (${kind})`, async () => {
      const t = transport({
        "/999/boards.json?page=2": () => new Response(null, { status: 302, headers: { Location: `${moved}?page=2` } }),
        [`${moved}?page=2`]: () => Response.json([board(2)], { headers: { Link: '<?page=3>; rel="next"' } }),
      }, built);
      const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: t.fetch, enableRetry: false });
      const page = await client.boards.listPage({ continuation: `${BASE_URL}/boards.json?page=2` });
      expect(page.items.map((b) => b.id)).toEqual(["2"]);
      expect(page.next).toBe(`${ORIGIN}${moved}?page=3`);
    });
  }
});

describe("a configure that changes the method's case", () => {
  it("is refused when it turns PATCH into patch, with nothing sent", async () => {
    const h = harness([json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch, enableRetry: false });
    const err = await refusal(client.boards.update("1", { name: "x" }, {
      configure: (request) => new Request(request.url, {
        method: "patch", headers: request.headers, body: request.body, duplex: "half",
      } as RequestInit),
    }));
    expect(err.code).toBe("usage");
    expect(h.transport).toHaveLength(0);
    expect(h.wire).toHaveLength(0);
  });

  it("is sent when fetch normalizes it back (get on a GET)", async () => {
    const h = harness([json(board(1))]);
    const client = createFizzyClient({ accessToken: "t", baseUrl: BASE_URL, fetch: h.fetch, enableRetry: false });
    const found = await client.boards.get("1", {
      configure: (request) => new Request(request.url, { method: "get", headers: request.headers }),
    });
    expect(found.id).toBe("1");
    expect(h.wire.map((w) => w.method)).toEqual(["GET"]);
  });
});
