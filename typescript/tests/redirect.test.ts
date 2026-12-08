/**
 * A redirect off the Fizzy origin is refused before anything is sent there, so no
 * credential the auth strategy set — Authorization, Cookie, or a header of the
 * caller's own — can follow it. Two real listeners on 127.0.0.1, so the redirect is
 * the one undici would follow, not a mock's idea of it.
 */
import { createServer, type IncomingHttpHeaders, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it } from "vitest";
import { createFizzyClient } from "../src/client.js";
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

  it("runs configure on each hop of a POST's 307, 308 and 303 from the SDK's request, transforming it once", async () => {
    // configure wraps the body and derives a header from the one it finds. Each hop
    // is rebuilt from the SDK's own request, so no hop carries configure's output
    // from the hop before, wrapped again.
    const seen: { method: string; path: string; counts: string | string[] | undefined; body: string; type?: string }[] = [];
    const hops: Record<string, [number, string]> = {
      "/999/boards.json": [307, "/999/a"],
      "/999/a": [308, "/999/b"],
      "/999/b": [303, "/999/c"],
    };
    const apiOrigin = await listen((req, res) => {
      const chunks: Buffer[] = [];
      req.on("data", (chunk: Buffer) => chunks.push(chunk));
      req.on("end", () => {
        seen.push({
          method: req.method!, path: req.url!, counts: req.headers["x-hop-count"],
          body: Buffer.concat(chunks).toString(), type: req.headers["content-type"],
        });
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
    });
    const entered: { method: string; count: string | null }[] = [];
    const encoder = new TextEncoder();
    const client = createFizzyClient({ auth: strategies.bearer!, baseUrl: `${apiOrigin}/999` });

    const created = await client.boards.create({ name: "B" }, {
      configure: (request) => {
        // Set by configure alone, so a hop carrying configure's output shows it here.
        const count = request.headers.get("X-Hop-Count");
        entered.push({ method: request.method, count });
        request.headers.set("X-Hop-Count", `${count ?? ""}+1`);
        if (!request.body) return;
        const wrap = new TransformStream<Uint8Array, Uint8Array>({
          start: (c) => c.enqueue(encoder.encode("<")),
          flush: (c) => c.enqueue(encoder.encode(">")),
        });
        return new Request(request, { body: request.body.pipeThrough(wrap), duplex: "half" } as RequestInit);
      },
    });

    expect(created.id).toBe("abc123");
    expect(entered).toEqual([
      { method: "POST", count: null }, { method: "POST", count: null },
      { method: "POST", count: null }, { method: "GET", count: null },
    ]);
    expect(seen.map((s) => [s.method, s.path, s.counts])).toEqual([
      ["POST", "/999/boards.json", "+1"],
      ["POST", "/999/a", "+1"],
      ["POST", "/999/b", "+1"],
      ["GET", "/999/c", "+1"],
    ]);
    // The SDK's body, wrapped exactly once on every POST hop.
    const posted = seen.slice(0, 3).map((s) => s.body);
    expect(new Set(posted).size).toBe(1);
    expect(posted[0]).toMatch(/^<[^<].*[^>]>$/);
    expect(JSON.parse(posted[0]!.slice(1, -1))).toMatchObject({ name: "B" });
    // The 303 turned it into a GET: no body, nothing describing one.
    expect(seen[3]!.body).toBe("");
    expect(seen[3]!.type).toBeUndefined();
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

  it("releases the replay copy of a body once no redirect needs it", async () => {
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
  // hop, before a 307 or 308 could resend the body in plaintext
  // (basecamp/basecamp-sdk#1178).
  for (const status of [301, 302, 303, 307, 308]) {
    for (const laterHop of [false, true]) {
      it(`refuses a ${status} down to http${laterHop ? " on a later hop" : ""}`, async () => {
        const sent: string[] = [];
        const answer = async (r: Request) => {
          sent.push(r.url);
          const location = laterHop && sent.length === 1 ? "/999/boards/moved" : "http://fizzy.do/999/boards?sig=SECRETVALUE";
          return new Response(null, { status, headers: { Location: location } });
        };
        const request = new Request("https://fizzy.do/999/boards", { method: "POST", body: "{}" });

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
