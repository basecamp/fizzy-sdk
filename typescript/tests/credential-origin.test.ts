/**
 * The client's credential goes to the API origin only, on the initial request
 * as on a redirect (fizzy #266). A raw call's per-call baseUrl can name any
 * origin, and the auth middleware authenticated whatever it was handed, so a
 * foreign host got the bearer Authorization or the session Cookie. Now such a
 * request is refused as usage before the credential is fetched or set, and
 * before anything is sent; the error names origins only.
 */
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it } from "vitest";
import { createFizzyClient } from "../src/client.js";
import { cookieAuth } from "../src/auth/cookie-auth.js";
import type { AuthStrategy } from "../src/auth-strategy.js";
import { FizzyError } from "../src/errors.js";
import type { RequestExecutor } from "../src/executor.js";

const SECRET = "SECRETQUERY";

const servers: Server[] = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => s.close(r))));
});

interface Listener { origin: string; seen: { url: string; credential: string | null }[] }

async function listen(host: "127.0.0.1" | "localhost"): Promise<Listener> {
  const seen: Listener["seen"] = [];
  const server = createServer((req, res) => {
    seen.push({ url: req.url ?? "", credential: req.headers.authorization ?? req.headers.cookie ?? null });
    res.setHeader("Content-Type", "application/json");
    res.end("[]");
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { origin: `http://${host}:${(server.address() as AddressInfo).port}`, seen };
}

/** Counts authenticate calls, so a refusal is shown to come before the credential. */
function counting(inner: AuthStrategy): { strategy: AuthStrategy; calls: () => number } {
  let calls = 0;
  return {
    strategy: { async authenticate(headers) { calls++; await inner.authenticate(headers); } },
    calls: () => calls,
  };
}

const strategies: Record<string, () => AuthStrategy> = {
  bearer: () => ({ async authenticate(headers) { headers.set("Authorization", "Bearer TOKEN"); } }),
  cookie: () => cookieAuth("session_token=SESSION"),
};

async function setup(name: string) {
  const api = await listen("127.0.0.1");
  // Two foreign origins: another port, and localhost (no localhost carve-out).
  const foreign = [await listen("127.0.0.1"), await listen("localhost")];
  const auth = counting(strategies[name]!());
  const client = createFizzyClient({ auth: auth.strategy, baseUrl: `${api.origin}/999`, enableRetry: false });
  return { api, foreign, auth, client, raw: client as unknown as Record<string, (path: string, init?: unknown) => Promise<unknown>> };
}

function expectRefused(err: unknown, foreignOrigin: string, apiOrigin: string): void {
  expect(err).toBeInstanceOf(FizzyError);
  const e = err as FizzyError;
  expect(e.code).toBe("usage");
  expect(e.message).toContain(foreignOrigin);
  expect(e.message).toContain(apiOrigin);
  // Origins only: no path, no query.
  expect(e.message).not.toContain(SECRET);
  expect(e.message).not.toContain("/999");
  expect(e.message).not.toContain("boards");
  expect(e.message).not.toContain("?");
}

describe("a request off the API origin", () => {
  for (const name of Object.keys(strategies)) {
    it(`is refused before authentication and before anything is sent (${name}, raw client baseUrl)`, async () => {
      const { api, foreign, auth, raw } = await setup(name);
      for (const other of foreign) {
        for (const [method, init] of [
          ["GET", {}],
          ["POST", { body: { name: "x" } }],
        ] as const) {
          const err = await raw[method]!("/boards.json", {
            ...init,
            baseUrl: `${other.origin}/999`,
            params: { query: { sig: SECRET } },
          }).then(() => undefined, (e: unknown) => e);
          expectRefused(err, other.origin, api.origin);
        }
      }
      expect(foreign.map((f) => f.seen.length)).toEqual([0, 0]);
      expect(api.seen).toHaveLength(0);
      expect(auth.calls()).toBe(0);
    });

    it(`is refused before authentication on a walk's follow-up page (${name})`, async () => {
      const { api, foreign, auth, client } = await setup(name);
      const fetchPage = (client as unknown as { __fetchPage: (url: string) => Promise<Response> }).__fetchPage;
      for (const other of foreign) {
        const err = await fetchPage(`${other.origin}/999/boards.json?sig=${SECRET}`).then(() => undefined, (e: unknown) => e);
        expectRefused(err, other.origin, api.origin);
      }
      expect(foreign.map((f) => f.seen.length)).toEqual([0, 0]);
      expect(auth.calls()).toBe(0);
    });

    it(`still sends the credential on the API origin (${name})`, async () => {
      const { api, auth, raw } = await setup(name);
      // A per-call baseUrl on the API origin is allowed.
      const result = (await raw.GET!("/boards.json", { baseUrl: `${api.origin}/999` })) as { error?: unknown };
      expect(result.error).toBeUndefined();
      expect(api.seen).toHaveLength(1);
      expect(api.seen[0]!.credential).toBe(name === "bearer" ? "Bearer TOKEN" : "session_token=SESSION");
      expect(auth.calls()).toBe(1);
    });
  }

  it("names a non-HTTP or unparsable target without echoing it", async () => {
    const { client } = await setup("bearer");
    const fetchPage = (client as unknown as { __fetchPage: (url: string) => Promise<Response> }).__fetchPage;
    const ftp = await fetchPage(`ftp://files.example/${SECRET}`).then(() => undefined, (e: unknown) => e);
    expect((ftp as FizzyError).code).toBe("usage");
    expect((ftp as FizzyError).message).toContain("ftp:");
    expect((ftp as FizzyError).message).not.toContain(SECRET);
    const bad = await fetchPage(`not a url ${SECRET}`).then(() => undefined, (e: unknown) => e);
    expect((bad as FizzyError).code).toBe("usage");
    expect((bad as FizzyError).message).not.toContain(SECRET);
  });

  it("refuses userinfo on the API origin", async () => {
    const { api, client } = await setup("bearer");
    const fetchPage = (client as unknown as { __fetchPage: (url: string) => Promise<Response> }).__fetchPage;
    const withUser = api.origin.replace("http://", `http://u:${SECRET}@`);
    const err = await fetchPage(`${withUser}/999/boards.json`).then(() => undefined, (e: unknown) => e);
    expect((err as FizzyError).code).toBe("usage");
    expect((err as FizzyError).message).not.toContain(SECRET);
    expect(api.seen).toHaveLength(0);
  });
});

describe("under an app executor, a request off the API origin", () => {
  async function setupExecutor() {
    const api = await listen("127.0.0.1");
    const foreign = [await listen("127.0.0.1"), await listen("localhost")];
    const handed: string[] = [];
    const executor: RequestExecutor = async (request) => {
      handed.push(request.url);
      return new Response("[]", { headers: { "Content-Type": "application/json" } });
    };
    const client = createFizzyClient({ baseUrl: `${api.origin}/999`, executor, enableRetry: false });
    return { api, foreign, handed, client, raw: client as unknown as Record<string, (path: string, init?: unknown) => Promise<unknown>> };
  }

  it("never reaches the executor (raw client baseUrl, GET and POST)", async () => {
    const { api, foreign, handed, raw } = await setupExecutor();
    for (const other of foreign) {
      for (const [method, init] of [["GET", {}], ["POST", { body: { name: "x" } }]] as const) {
        const err = await raw[method]!("/boards.json", {
          ...init,
          baseUrl: `${other.origin}/999`,
          params: { query: { sig: SECRET } },
        }).then(() => undefined, (e: unknown) => e);
        expectRefused(err, other.origin, api.origin);
      }
    }
    expect(handed).toEqual([]);
    expect(foreign.map((f) => f.seen.length)).toEqual([0, 0]);
  });

  it("never reaches the executor on a walk's follow-up page", async () => {
    const { api, foreign, handed, client } = await setupExecutor();
    const fetchPage = (client as unknown as { __fetchPage: (url: string) => Promise<Response> }).__fetchPage;
    for (const other of foreign) {
      const err = await fetchPage(`${other.origin}/999/boards.json?sig=${SECRET}`).then(() => undefined, (e: unknown) => e);
      expectRefused(err, other.origin, api.origin);
    }
    expect(handed).toEqual([]);
  });

  it("still reaches the executor on the API origin", async () => {
    const { api, handed, raw } = await setupExecutor();
    const result = (await raw.GET!("/boards.json", { baseUrl: `${api.origin}/999` })) as { error?: unknown };
    expect(result.error).toBeUndefined();
    expect(handed).toEqual([`${api.origin}/999/boards.json`]);
  });
});
