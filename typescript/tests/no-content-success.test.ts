/**
 * UpdateBoard's two successes: 200 with the board, which it resolves to
 * decoded, and 204 with no body (the update removed the caller's own access to
 * the board), which it resolves to undefined: no error, no empty board. Real
 * listener on 127.0.0.1. The signature is pinned in tests/types/no-content-success.ts.
 */
import { createServer, type Server, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it } from "vitest";
import { createFizzyClient } from "../src/index.js";

const board = {
  id: "42", name: "Renamed", all_access: false,
  created_at: "2026-01-01T00:00:00Z", url: "https://fizzy.do/999/boards/42",
};

const servers: Server[] = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => s.close(r))));
});

async function answering(answer: (res: ServerResponse) => void) {
  const bodies: unknown[] = [];
  const server = createServer((req, res) => {
    let text = "";
    req.on("data", (chunk) => { text += chunk; });
    req.on("end", () => {
      bodies.push(text ? JSON.parse(text) : null);
      answer(res);
    });
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  return {
    bodies,
    client: createFizzyClient({ baseUrl: `${origin}/999`, accessToken: "token", developmentHttpHosts: ["127.0.0.1"], enableRetry: false }),
  };
}

describe("BoardsService.update", () => {
  it("resolves to the decoded board on a 200", async () => {
    const { client, bodies } = await answering((res) => {
      res.setHeader("Content-Type", "application/json");
      res.end(JSON.stringify(board));
    });
    const updated = await client.boards.update("42", { name: "Renamed" });
    expect(updated).toEqual(board);
    expect(bodies).toEqual([{ name: "Renamed" }]);
  });

  it("resolves to undefined on a 204 with an empty body, without an error", async () => {
    const { client, bodies } = await answering((res) => {
      res.statusCode = 204;
      res.end();
    });
    const updated = await client.boards.update("42", { allAccess: false, userIds: ["7"] });
    expect(updated).toBeUndefined();
    expect(bodies).toEqual([{ all_access: false, user_ids: ["7"] }]);
  });

  it("resolves to undefined on a 204 that still names a JSON content type", async () => {
    const { client } = await answering((res) => {
      res.statusCode = 204;
      res.setHeader("Content-Type", "application/json");
      res.end();
    });
    await expect(client.boards.update("42", { allAccess: false })).resolves.toBeUndefined();
  });

  it("refuses a 200 with an empty body rather than resolving to no board", async () => {
    const { client } = await answering((res) => {
      res.setHeader("Content-Type", "application/json");
      res.setHeader("Content-Length", "0");
      res.end();
    });
    await expect(client.boards.update("42", { name: "Renamed" })).rejects.toMatchObject({ code: "api_error" });
  });

  it("refuses a 200 with no body and no length", async () => {
    const { client } = await answering((res) => {
      res.end();
    });
    await expect(client.boards.update("42", { name: "Renamed" })).rejects.toMatchObject({ code: "api_error" });
  });
});
