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
});
