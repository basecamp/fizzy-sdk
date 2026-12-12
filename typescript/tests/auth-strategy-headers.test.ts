/**
 * On the ordinary stack (no executor), the SDK's Accept, User-Agent and
 * Content-Type go out over whatever the auth strategy wrote, on every send: a
 * retry, a read's 303 hop and a walk's later page included. Only the
 * credentials (Authorization, Cookie) are the strategy's. A write's 303 is
 * never followed. Real listener on 127.0.0.1.
 */
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it } from "vitest";
import { createFizzyClient } from "../src/index.js";
import type { AuthStrategy } from "../src/auth-strategy.js";

const board = {
  id: "abc123", name: "Board", all_access: true,
  created_at: "2026-01-01T00:00:00Z", url: "https://fizzy.do/999/boards/abc123",
};

const servers: Server[] = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => s.close(r))));
});

const describingAuth: AuthStrategy = {
  authenticate: async (h) => {
    h.set("Authorization", "Bearer token");
    h.set("Cookie", "session_token=auth");
    h.set("Accept", "application/xml");
    h.set("User-Agent", "strategy/1.0");
    h.set("Content-Type", "text/plain");
  },
};

type Send = { method: string; path: string; headers: Record<string, string[]> };
const NAMES = ["accept", "user-agent", "content-type", "authorization", "cookie"];

async function recording(answer: (req: IncomingMessage, n: number, res: ServerResponse, origin: string) => void) {
  const sends: Send[] = [];
  let origin = "";
  const server = createServer((req, res) => {
    const headers: Record<string, string[]> = Object.fromEntries(NAMES.map((n) => [n, [] as string[]]));
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      const name = req.rawHeaders[i]!.toLowerCase();
      if (NAMES.includes(name)) headers[name]!.push(req.rawHeaders[i + 1]!);
    }
    sends.push({ method: req.method!, path: req.url!, headers });
    req.resume();
    req.on("end", () => answer(req, sends.length, res, origin));
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  return { sends, client: createFizzyClient({ baseUrl: `${origin}/999`, userAgent: "app/1.0", auth: describingAuth }) };
}

const sent = (method: string, path: string, contentType: string[]): Send => ({
  method, path,
  headers: {
    accept: ["application/json"], "user-agent": ["app/1.0"], "content-type": contentType,
    authorization: ["Bearer token"], cookie: ["session_token=auth"],
  },
});

describe("the SDK's Accept, User-Agent and Content-Type over the auth strategy's, on the ordinary stack", () => {
  it("on a GET answered 303 and the hop it follows", async () => {
    const { sends, client } = await recording((req, _n, res) => {
      if (req.url === "/999/boards/abc123") {
        res.statusCode = 303;
        res.setHeader("Location", "/999/boards/moved");
        res.end();
      } else {
        res.setHeader("Content-Type", "application/json");
        res.end(JSON.stringify(board));
      }
    });
    await client.boards.get("abc123");
    expect(sends).toEqual([
      // The SDK's Content-Type (not the strategy's text/plain) on the read and its hop alike.
      sent("GET", "/999/boards/abc123", ["application/json"]),
      sent("GET", "/999/boards/moved", ["application/json"]),
    ]);
  });

  it("on a POST answered 303, sent once and never turned into a GET", async () => {
    const { sends, client } = await recording((_req, _n, res) => {
      res.statusCode = 303;
      res.setHeader("Location", "/999/boards/abc123");
      res.end();
    });
    const error = await client.boards.create({ name: "New" }).then(() => undefined, (e: unknown) => e);
    expect((error as { code?: string }).code).toBe("api_error");
    expect((error as { httpStatus?: number }).httpStatus).toBe(303);
    expect(sends).toEqual([sent("POST", "/999/boards.json", ["application/json"])]);
  });

  it("on an idempotent PATCH answered 503 and its retry", async () => {
    const { sends, client } = await recording((_req, n, res) => {
      res.setHeader("Content-Type", "application/json");
      if (n === 1) {
        res.statusCode = 503;
        res.setHeader("Retry-After", "0");
        res.end("{}");
      } else {
        res.end(JSON.stringify(board));
      }
    });
    await client.boards.update("abc123", { name: "Renamed" });
    expect(sends).toEqual([
      sent("PATCH", "/999/boards/abc123", ["application/json"]),
      sent("PATCH", "/999/boards/abc123", ["application/json"]),
    ]);
  });

  it("on a walk's next page", async () => {
    const { sends, client } = await recording((_req, n, res, origin) => {
      res.setHeader("Content-Type", "application/json");
      if (n === 1) res.setHeader("Link", `<${origin}/999/boards.json?page=2>; rel="next"`);
      res.end(JSON.stringify(n === 1 ? [board] : []));
    });
    await client.boards.list();
    // A page read has no body of its own, so its Content-Type is not compared.
    const { "content-type": _expected, ...expected } = sent("GET", "", []).headers;
    expect(sends.map((s) => s.path)).toEqual(["/999/boards.json", "/999/boards.json?page=2"]);
    expect(sends.map(({ headers: { "content-type": _sent, ...rest } }) => rest)).toEqual([expected, expected]);
  });
});
