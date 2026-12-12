/**
 * A redirect off the Fizzy origin is refused before anything is sent there, so no
 * credential the auth strategy set — Authorization, Cookie, or a header of the
 * caller's own — can follow it. Two real listeners on 127.0.0.1, so the redirect is
 * the one undici would follow, not a mock's idea of it.
 */
import { createServer, type IncomingHttpHeaders, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it, vi } from "vitest";
import createClient from "openapi-fetch";
import { createFizzyClient, createRetryMiddleware } from "../src/client.js";
import { defaultExecutor } from "../src/executor.js";
import type { AuthStrategy } from "../src/auth-strategy.js";
import { FizzyError } from "../src/errors.js";
import type { RequestResult } from "../src/hooks.js";
import { fetchOnOrigin } from "../src/redirect.js";

const board = {
  id: "abc123", name: "Board", all_access: true,
  created_at: "2026-01-01T00:00:00Z", url: "https://fizzy.do/999/boards/abc123",
};

const strategies: Record<string, AuthStrategy> = {
  bearer: { authenticate: async (h) => { h.set("Authorization", "Bearer bearer-secret"); } },
  cookie: { authenticate: async (h) => { h.set("Cookie", "session_token=session-secret"); } },
  custom: { authenticate: async (h) => { h.set("X-Api-Key", "custom-secret"); } },
};

const servers: Server[] = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => s.close(r))));
});

async function listen(handler: Parameters<typeof createServer>[1]): Promise<string> {
  const server = createServer(handler);
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

describe("redirects", () => {
  for (const [name, auth] of Object.entries(strategies)) {
    it(`refuses a redirect off the origin with nothing sent there (${name})`, async () => {
      const foreign: IncomingHttpHeaders[] = [];
      const foreignOrigin = await listen((req, res) => {
        foreign.push(req.headers);
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify(board));
      });
      let apiRequests = 0;
      const apiOrigin = await listen((_req, res) => {
        apiRequests++;
        res.statusCode = 302;
        res.setHeader("Location", `${foreignOrigin}/collect?sig=1`);
        res.end();
      });

      const client = createFizzyClient({ auth, baseUrl: `${apiOrigin}/999` });
      const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);

      expect(foreign, "the foreign origin received a request").toEqual([]);
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("usage");
      expect((error as FizzyError).message).toContain(foreignOrigin);
      expect((error as FizzyError).message).not.toContain("/collect");
      expect(apiRequests).toBe(1);
    });
  }

  it("follows a redirect on the same origin with credentials", async () => {
    const seen: { path: string; cookie?: string }[] = [];
    const apiOrigin = await listen((req, res) => {
      seen.push({ path: req.url!, cookie: req.headers.cookie });
      if (req.url === "/999/boards/abc123") {
        res.statusCode = 302;
        res.setHeader("Location", "/999/boards/moved");
        res.end();
      } else {
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify(board));
      }
    });

    const client = createFizzyClient({ auth: strategies.cookie!, baseUrl: `${apiOrigin}/999` });
    const result = await client.boards.get("abc123");

    expect(result.id).toBe("abc123");
    expect(seen).toEqual([
      { path: "/999/boards/abc123", cookie: "session_token=session-secret" },
      { path: "/999/boards/moved", cookie: "session_token=session-secret" },
    ]);
  });

  it("runs configure on each hop of a read's 307, 308 and 303 from the SDK's request, transforming it once", async () => {
    // configure derives a header from the one it finds. Each hop is rebuilt
    // from the SDK's own request, so no hop carries configure's output from the
    // hop before, transformed again. Only a read is followed, and it stays a
    // GET on every status.
    const seen: { method: string; path: string; counts: string | string[] | undefined }[] = [];
    const hops: Record<string, [number, string]> = {
      "/999/boards/abc123": [307, "/999/a"],
      "/999/a": [308, "/999/b"],
      "/999/b": [303, "/999/c"],
    };
    const apiOrigin = await listen((req, res) => {
      seen.push({ method: req.method!, path: req.url!, counts: req.headers["x-hop-count"] });
      const hop = hops[req.url!];
      if (hop) {
        res.statusCode = hop[0];
        res.setHeader("Location", hop[1]);
        res.end();
      } else {
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify(board));
      }
    });
    const entered: { method: string; count: string | null }[] = [];
    const client = createFizzyClient({ auth: strategies.bearer!, baseUrl: `${apiOrigin}/999` });

    const read = await client.boards.get("abc123", {
      configure: (request) => {
        // Set by configure alone, so a hop carrying configure's output shows it here.
        const count = request.headers.get("X-Hop-Count");
        entered.push({ method: request.method, count });
        request.headers.set("X-Hop-Count", `${count ?? ""}+1`);
      },
    });

    expect(read.id).toBe("abc123");
    expect(entered).toEqual([
      { method: "GET", count: null }, { method: "GET", count: null },
      { method: "GET", count: null }, { method: "GET", count: null },
    ]);
    expect(seen.map((s) => [s.method, s.path, s.counts])).toEqual([
      ["GET", "/999/boards/abc123", "+1"],
      ["GET", "/999/a", "+1"],
      ["GET", "/999/b", "+1"],
      ["GET", "/999/c", "+1"],
    ]);
  });

  it("reports the refusal to onRequestEnd", async () => {
    const foreignOrigin = await listen((_req, res) => res.end("{}"));
    const apiOrigin = await listen((_req, res) => {
      res.statusCode = 302;
      res.setHeader("Location", `${foreignOrigin}/collect`);
      res.end();
    });
    const ends: RequestResult[] = [];
    const client = createFizzyClient({
      auth: strategies.custom!, baseUrl: `${apiOrigin}/999`,
      hooks: { onRequestEnd: (_info, result) => { ends.push(result); } },
    });

    await client.boards.get("abc123").catch(() => {});

    expect(ends).toHaveLength(1);
    expect(ends[0]!.error).toBeInstanceOf(FizzyError);
    expect((ends[0]!.error as FizzyError).code).toBe("usage");
  });

  it("reports a refusal met on a retry to onRequestEnd", async () => {
    const foreignOrigin = await listen((_req, res) => res.end("{}"));
    let apiRequests = 0;
    const apiOrigin = await listen((_req, res) => {
      apiRequests++;
      if (apiRequests === 1) {
        res.statusCode = 503;
        res.setHeader("Retry-After", "0");
      } else {
        res.statusCode = 302;
        res.setHeader("Location", `${foreignOrigin}/collect`);
      }
      res.end();
    });
    const ends: RequestResult[] = [];
    const client = createFizzyClient({
      auth: strategies.custom!, baseUrl: `${apiOrigin}/999`,
      hooks: { onRequestEnd: (_info, result) => { ends.push(result); } },
    });

    const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);

    expect(apiRequests).toBe(2);
    expect((error as FizzyError).code).toBe("usage");
    expect(ends.at(-1)?.error).toBe(error);
  });

  it("rejects an empty base URL as a usage error", () => {
    let error: unknown;
    try { createFizzyClient({ accessToken: "t", baseUrl: "" }); } catch (e) { error = e; }
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
  });

  it("keeps no replay copy of a write's body: the transport's cancel reaches the caller's stream", async () => {
    let cancelled = false;
    const body = new ReadableStream({
      start(c) { c.enqueue(new TextEncoder().encode("{}")); },
      cancel() { cancelled = true; },
    });
    const request = new Request("https://fizzy.do/999/boards", {
      method: "POST", body, duplex: "half",
    } as RequestInit);
    let outgoing: Promise<void> | undefined;
    const ok = async (r: Request) => { outgoing = r.body?.cancel(); return new Response("{}", { status: 201 }); };

    await fetchOnOrigin("https://fizzy.do", request, ok as typeof fetch);
    await outgoing;

    expect(cancelled).toBe(true);
  });

  // https to http on the same host is a different origin, so it is refused on any
  // hop (basecamp/basecamp-sdk#1178). A first-hop POST pins the precedence: the
  // origin refusal is usage for a write too, ahead of the write rule. A later
  // hop needs a read, the only kind followed to one.
  for (const status of [301, 302, 303, 307, 308]) {
    for (const laterHop of [false, true]) {
      it(`refuses a ${status} down to http${laterHop ? " on a later hop" : ""}`, async () => {
        const sent: string[] = [];
        const answer = async (r: Request) => {
          sent.push(r.url);
          const location = laterHop && sent.length === 1 ? "/999/boards/moved" : "http://fizzy.do/999/boards?sig=SECRETVALUE";
          return new Response(null, { status, headers: { Location: location } });
        };
        const request = laterHop
          ? new Request("https://fizzy.do/999/boards")
          : new Request("https://fizzy.do/999/boards", { method: "POST", body: "{}" });

        const error = await fetchOnOrigin("https://fizzy.do", request, answer as typeof fetch).then(() => null, (e: unknown) => e);

        expect(error).toBeInstanceOf(FizzyError);
        expect((error as FizzyError).code).toBe("usage");
        expect((error as FizzyError).retryable).toBe(false);
        expect((error as FizzyError).message).toContain("http://fizzy.do");
        expect((error as FizzyError).message).not.toContain("SECRETVALUE");
        expect(sent.every((url) => url.startsWith("https:"))).toBe(true);
        expect(sent).toHaveLength(laterHop ? 2 : 1);
      });
    }
  }

  it("refuses an unparsable Location without its text", async () => {
    const sent: string[] = [];
    const answer = async (r: Request) => {
      sent.push(r.url);
      return new Response(null, { status: 302, headers: { Location: "http://[::1/x?sig=SECRETVALUE" } });
    };
    const error = await fetchOnOrigin("https://fizzy.do", new Request("https://fizzy.do/999/boards"), answer as typeof fetch)
      .then(() => null, (e: unknown) => e);

    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
    expect(String(error)).not.toContain("SECRETVALUE");
    expect(sent).toHaveLength(1);
  });
});

/**
 * A redirect answering a write (any method but GET or HEAD) is never followed,
 * on any origin (basecamp-sdk SPEC §13 "Redirect Handling", basecamp-sdk#1217):
 * a 307 or 308 would resend the write's body to another resource, and a 301,
 * 302 or 303 would turn it into a GET whose answer reads as the write's
 * success. The 3xx surfaces as a non-retryable api_error carrying its status
 * and request id, with nothing sent to the Location. The origin refusals stay
 * first, as usage, for every method.
 */
describe("a redirect of a write", () => {
  const STATUSES = [301, 302, 303, 307, 308] as const;

  /** An API origin that answers every write with `status` to /landed?sig=SECRETVALUE, and counts what reaches /landed. */
  async function redirectingWrites(status: number) {
    const writes: { method: string; path: string; body: string }[] = [];
    const landed: string[] = [];
    const apiOrigin = await listen((req, res) => {
      const chunks: Buffer[] = [];
      req.on("data", (c: Buffer) => chunks.push(c));
      req.on("end", () => {
        if (req.url!.startsWith("/landed")) {
          landed.push(`${req.method} ${req.url}`);
          res.setHeader("Content-Type", "application/json");
          res.end(JSON.stringify(board));
          return;
        }
        writes.push({ method: req.method!, path: req.url!, body: Buffer.concat(chunks).toString() });
        res.statusCode = status;
        res.setHeader("Location", "/landed?sig=SECRETVALUE");
        res.setHeader("X-Request-Id", `req-${status}`);
        res.end();
      });
    });
    return { apiOrigin, writes, landed };
  }

  function expectRefused(error: unknown, status: number): void {
    expect(error).toBeInstanceOf(FizzyError);
    const e = error as FizzyError;
    expect(e.code).toBe("api_error");
    expect(e.httpStatus).toBe(status);
    expect(e.requestId).toBe(`req-${status}`);
    expect(e.retryable).toBe(false);
    expect(e.message).not.toContain("SECRETVALUE");
    expect(e.message).not.toContain("/landed");
  }

  for (const status of STATUSES) {
    it(`a ${status} answering a POST, PATCH or DELETE on the client's stack is api_error ${status}, sent once, its Location never asked`, async () => {
      const t = await redirectingWrites(status);
      // Retry on (the default), so a retryable verdict would resend the PATCH.
      const client = createFizzyClient({ auth: strategies.bearer!, baseUrl: `${t.apiOrigin}/999` });
      const calls: Array<[string, () => Promise<unknown>]> = [
        ["POST", () => client.boards.create({ name: "New" })],
        ["PATCH", () => client.boards.update("abc123", { name: "Renamed" })],
        ["DELETE", () => client.boards.delete("abc123")],
      ];
      for (const [method, call] of calls) {
        const before = t.writes.length;
        const error = await call().then(() => undefined, (e: unknown) => e);
        expectRefused(error, status);
        expect(t.writes.slice(before).map((w) => w.method)).toEqual([method]);
      }
      expect(t.landed).toEqual([]);
    });

    it(`a ${status} answering a PATCH through defaultExecutor rejects with api_error ${status}, sent once, its Location never asked`, async () => {
      const t = await redirectingWrites(status);
      const baseUrl = `${t.apiOrigin}/999`;
      const sdk = defaultExecutor({ auth: strategies.cookie!, baseUrl });
      let rejected: unknown;
      const client = createFizzyClient({
        baseUrl,
        executor: async (request) => {
          try {
            return await sdk(request);
          } catch (error) {
            rejected = error;
            throw error;
          }
        },
      });
      const error = await client.boards.update("abc123", { name: "Renamed" }).then(() => undefined, (e: unknown) => e);
      // The executor itself rejects (it never resolves with the 3xx), and the client surfaces that rejection.
      expectRefused(rejected, status);
      expect(error).toBe(rejected);
      expect(t.writes.map((w) => [w.method, w.body])).toEqual([["PATCH", JSON.stringify({ name: "Renamed" })]]);
      expect(t.landed).toEqual([]);
    });
  }

  it("a PUT's 307 or 308 is never resent with its body, and a 301, 302 or 303 never becomes a GET", async () => {
    for (const status of STATUSES) {
      const sent: { method: string; url: string }[] = [];
      const answer = async (r: Request) => {
        sent.push({ method: r.method, url: r.url });
        return new Response(null, { status, headers: { Location: "/999/elsewhere.json", "X-Request-Id": `req-${status}` } });
      };
      const request = new Request("https://fizzy.do/999/boards/abc123/entropy.json", { method: "PUT", body: '{"a":1}' });
      const error = await fetchOnOrigin("https://fizzy.do", request, answer as typeof fetch).then(() => null, (e: unknown) => e);
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("api_error");
      expect((error as FizzyError).httpStatus).toBe(status);
      expect((error as FizzyError).requestId).toBe(`req-${status}`);
      expect(sent).toEqual([{ method: "PUT", url: "https://fizzy.do/999/boards/abc123/entropy.json" }]);
    }
  });

  it("a write's 3xx with no Location, or an empty one, is the same api_error, sent once; a read's is still its answer", async () => {
    for (const status of STATUSES) {
      for (const headers of [{ "X-Request-Id": `req-${status}` }, { Location: "", "X-Request-Id": `req-${status}` }]) {
        for (const method of ["POST", "PUT", "PATCH", "DELETE"]) {
          const sent: string[] = [];
          const answer = async (r: Request) => { sent.push(r.method); return new Response(null, { status, headers }); };
          const request = new Request("https://fizzy.do/999/boards/abc123", { method, body: '{"a":1}' });
          const error = await fetchOnOrigin("https://fizzy.do", request, answer as typeof fetch).then(() => null, (e: unknown) => e);
          expect(error, `${method} ${status}`).toBeInstanceOf(FizzyError);
          const e = error as FizzyError;
          expect([e.code, e.httpStatus, e.requestId, e.retryable]).toEqual(["api_error", status, `req-${status}`, false]);
          expect(sent).toEqual([method]);
        }
        for (const method of ["GET", "HEAD"]) {
          const sent: string[] = [];
          const answer = async (r: Request) => { sent.push(r.method); return new Response(null, { status, headers }); };
          const response = await fetchOnOrigin("https://fizzy.do", new Request("https://fizzy.do/999/boards", { method }), answer as typeof fetch);
          expect(response.status).toBe(status);
          expect(sent).toEqual([method]);
        }
      }
    }
  });

  it("a redirect settles while a custom fetch still holds the other copy of its body", async () => {
    // Cancelling one branch of a tee settles only once the other is done, so
    // a transport that keeps a clone for its logs must not hold up the call.
    for (const location of [undefined, "/999/elsewhere"]) {
      const kept: Response[] = [];
      const answer = async () => {
        const response = new Response("moved", { status: 307, headers: location ? { Location: location } : {} });
        kept.push(response);
        return response.clone();
      };
      const request = new Request("https://fizzy.do/999/boards/abc123", { method: "PUT", body: '{"a":1}' });
      const call = fetchOnOrigin("https://fizzy.do", request, answer as typeof fetch).then(() => "answered", (e: unknown) => (e as FizzyError).code);
      const pending = new Promise((resolve) => setTimeout(resolve, 500, "still pending"));
      expect(await Promise.race([call, pending]), String(location)).toBe("api_error");
      expect(await kept[0]!.text()).toBe("moved");
    }
  });

  it("a write's thrown redirect leaves no buffered body in the retry middleware", async () => {
    const bodies = new Map<string, ArrayBuffer | null>();
    const raw = createClient<Record<string, never>>({
      baseUrl: "https://fizzy.do/999",
      fetch: (request: Request) => fetchOnOrigin("https://fizzy.do", request, (async () =>
        new Response(null, { status: 307, headers: { Location: "/999/elsewhere", "X-Request-Id": "req" } })) as typeof fetch),
    });
    raw.use(createRetryMiddleware(async () => { throw new Error("no retry expected"); }, undefined, undefined, undefined, undefined, bodies));
    for (const method of ["POST", "PUT", "PATCH"] as const) {
      const call = (raw as any)[method]("/boards/abc123", { body: { name: "Renamed" } }) as Promise<unknown>;
      const error = await call.then(() => null, (e: unknown) => e);
      expect((error as FizzyError).code, method).toBe("api_error");
      expect([...bodies.keys()], method).toEqual([]);
    }
  });

  it("two writes to one URL in the same millisecond keep their own bodies when one throws and the other is retried", async () => {
    const now = vi.spyOn(Date, "now").mockReturnValue(1_800_000_000_000);
    try {
      let keptSeen!: () => void;
      const keptArrived = new Promise<void>((resolve) => { keptSeen = resolve; });
      let thrownCall: Promise<unknown> = Promise.resolve();
      const retried: string[] = [];
      const transport = async (r: Request) => {
        const body = await r.clone().text();
        if (r.headers.get("X-Retry-Attempt")) {
          retried.push(body);
          return Response.json(board);
        }
        if (body.includes("thrown")) {
          // Answered only once the other write's body is buffered too.
          await keptArrived;
          return new Response(null, { status: 307, headers: { Location: "/999/elsewhere", "X-Request-Id": "req" } });
        }
        keptSeen();
        // Rate-limited only after the other write has thrown and been cleaned up.
        await thrownCall.catch(() => {});
        return new Response(null, { status: 429, headers: { "Retry-After": "0" } });
      };
      const client = createFizzyClient({ accessToken: "tok", baseUrl: "https://fizzy.do/999", fetch: transport });
      thrownCall = client.boards.update("abc123", { name: "thrown" });
      const keptCall = client.boards.update("abc123", { name: "kept" });
      expect(((await thrownCall.then(() => null, (e: unknown) => e)) as FizzyError).code).toBe("api_error");
      await keptCall;
      expect(retried).toEqual([JSON.stringify({ name: "kept" })]);
    } finally {
      now.mockRestore();
    }
  });

  it("a GET or HEAD redirect on the origin is still followed, keeping its method", async () => {
    for (const method of ["GET", "HEAD"]) {
      const sent: string[] = [];
      const answer = async (r: Request) => {
        sent.push(`${r.method} ${new URL(r.url).pathname}`);
        return sent.length === 1
          ? new Response(null, { status: 303, headers: { Location: "/999/moved" } })
          : new Response(null, { status: 200 });
      };
      const response = await fetchOnOrigin("https://fizzy.do", new Request("https://fizzy.do/999/boards", { method }), answer as typeof fetch);
      expect(response.status).toBe(200);
      expect(sent).toEqual([`${method} /999/boards`, `${method} /999/moved`]);
    }
  });

  describe("the origin refusals come first, as usage, for a write too", () => {
    for (const [label, location] of [
      ["off the origin", "https://elsewhere.example/landed?sig=SECRETVALUE"],
      ["to a URL carrying userinfo", "https://user:pw@fizzy.do/landed?sig=SECRETVALUE"],
      ["to an unparsable Location", "http://[::1/landed?sig=SECRETVALUE"],
    ] as const) {
      for (const status of [302, 307]) {
        it(`a POST's ${status} ${label} is usage, not api_error`, async () => {
          const sent: string[] = [];
          const answer = async (r: Request) => {
            sent.push(r.url);
            return new Response(null, { status, headers: { Location: location, "X-Request-Id": "req" } });
          };
          const request = new Request("https://fizzy.do/999/boards", { method: "POST", body: "{}" });
          const error = await fetchOnOrigin("https://fizzy.do", request, answer as typeof fetch).then(() => null, (e: unknown) => e);
          expect(error).toBeInstanceOf(FizzyError);
          expect((error as FizzyError).code).toBe("usage");
          expect(String((error as FizzyError).message)).not.toContain("SECRETVALUE");
          expect(sent).toEqual(["https://fizzy.do/999/boards"]);
        });
      }
    }
  });

  describe("in a browser, where a manual redirect is opaque", () => {
    /** What a browser hands back for a redirect it was told not to follow. */
    const opaque = (sent: Request[]) => async (r: Request) => {
      sent.push(r);
      return Object.defineProperty(new Response(null, { status: 200 }), "type", { value: "opaqueredirect" });
    };

    it("a write's opaque redirect is a non-retryable api_error with no status, sent once", async () => {
      for (const method of ["POST", "PUT", "PATCH", "DELETE"]) {
        const sent: Request[] = [];
        const request = new Request("https://fizzy.do/999/boards", { method, body: "{}" });
        const error = await fetchOnOrigin("https://fizzy.do", request, opaque(sent) as typeof fetch).then(() => null, (e: unknown) => e);
        expect(error).toBeInstanceOf(FizzyError);
        expect((error as FizzyError).code).toBe("api_error");
        // Not a network blip: nothing retries it.
        expect((error as FizzyError).retryable).toBe(false);
        expect((error as FizzyError).httpStatus).toBeUndefined();
        expect((error as FizzyError).message).toContain("redirect of a write");
        expect(sent).toHaveLength(1);
      }
    });

    it("a read's opaque redirect stays the usage refusal", async () => {
      const sent: Request[] = [];
      const error = await fetchOnOrigin("https://fizzy.do", new Request("https://fizzy.do/999/boards"), opaque(sent) as typeof fetch)
        .then(() => null, (e: unknown) => e);
      expect((error as FizzyError).code).toBe("usage");
      expect(sent).toHaveLength(1);
    });

    it("through the client with retry on, a PATCH's opaque redirect reaches the transport once", async () => {
      const sent: Request[] = [];
      const client = createFizzyClient({ accessToken: "tok", baseUrl: "https://fizzy.do/999", fetch: opaque(sent) });
      const error = await client.boards.update("abc123", { name: "Renamed" }).then(() => undefined, (e: unknown) => e);
      expect((error as FizzyError).code).toBe("api_error");
      expect((error as FizzyError).retryable).toBe(false);
      expect(sent.map((r) => r.method)).toEqual(["PATCH"]);
    });
  });
});

describe("the default executor's redirects of a request let through to localhost", () => {
  // A request on localhost is let through whatever baseUrl is, for
  // development; its redirects are judged against its own origin, as
  // basecamp-sdk's transport judges them (`new URL(request.url).origin`).
  const request = (url: string) => ({
    operation: { service: "Board", operation: "GetBoard", resourceType: "board", isMutation: false },
    method: "GET",
    url,
    headers: new Headers({ Accept: "application/json" }),
    body: null,
    idempotent: true,
    requestOptions: {},
  });

  it("follows a read's redirect on the localhost origin, which baseUrl's origin is not", async () => {
    const hits: string[] = [];
    const origin = await listen((req, res) => {
      hits.push(req.url ?? "");
      if (req.url === "/999/boards/1") res.writeHead(302, { Location: "/999/boards/2" }).end();
      else res.writeHead(200, { "Content-Type": "application/json" }).end('{"id":"2"}');
    });
    const sdk = defaultExecutor({ accessToken: "tok", baseUrl: "https://app.fizzy.do" });
    const response = await sdk(request(`${origin}/999/boards/1`));
    expect(response.status).toBe(200);
    expect(await response.text()).toBe('{"id":"2"}');
    expect(hits).toEqual(["/999/boards/1", "/999/boards/2"]);
  });

  it("refuses a localhost read's redirect to another origin, baseUrl's included, sending nothing there", async () => {
    const api: string[] = [];
    const apiOrigin = await listen((req, res) => {
      api.push(req.url ?? "");
      res.writeHead(200).end("{}");
    });
    const local = await listen((_req, res) => {
      res.writeHead(302, { Location: `${apiOrigin}/999/boards/2` }).end();
    });
    // The API origin is a 127.0.0.1 port too, so name the local listener as localhost: another origin.
    const sdk = defaultExecutor({ accessToken: "tok", baseUrl: apiOrigin });
    const error = await sdk(request(local.replace("127.0.0.1", "localhost") + "/999/boards/1")).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
    expect(api).toEqual([]);
  });

  it("refuses a baseUrl read's redirect to a loopback origin, sending nothing there", async () => {
    const local: string[] = [];
    const loop = await listen((req, res) => {
      local.push(req.url ?? "");
      res.writeHead(200).end("{}");
    });
    const apiOrigin = await listen((_req, res) => {
      res.writeHead(302, { Location: `${loop.replace("127.0.0.1", "localhost")}/999/boards/2` }).end();
    });
    const sdk = defaultExecutor({ accessToken: "tok", baseUrl: apiOrigin });
    const error = await sdk(request(`${apiOrigin}/999/boards/1`)).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("usage");
    expect(local).toEqual([]);
  });
});
