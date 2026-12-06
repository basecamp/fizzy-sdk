/**
 * A credential that Headers refuses must not reach the error. Headers.set throws a
 * TypeError that quotes the whole value, so a token or session cookie with a stray
 * CR or LF inside it reached the caller, the hooks, and any log or trace they feed.
 */
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { inspect } from "node:util";
import { afterEach, describe, expect, it } from "vitest";
import { createFizzyClient, fetchAllPages } from "../src/client.js";
import { cookieAuth } from "../src/auth/cookie-auth.js";
import type { AuthStrategy } from "../src/auth-strategy.js";
import { FizzyError } from "../src/errors.js";

const SECRET = "SECRETVALUE";

const servers: Server[] = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => s.close(r))));
});

async function listen(): Promise<{ origin: string; requests: () => number }> {
  let requests = 0;
  const server = createServer((_req, res) => {
    requests++;
    res.setHeader("Content-Type", "application/json");
    res.end("{}");
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { origin: `http://127.0.0.1:${(server.address() as AddressInfo).port}`, requests: () => requests };
}

function renderings(value: unknown): string {
  const parts: string[] = [];
  for (let e = value, depth = 0; e && depth < 8; e = (e as { cause?: unknown }).cause, depth++) {
    parts.push(String(e), inspect(e, { depth: Infinity, showHidden: true }));
    if (e instanceof Error) parts.push(e.message, e.stack ?? "");
  }
  return parts.join("\n");
}

const strategies: Record<string, () => { accessToken: string } | { auth: AuthStrategy }> = {
  bearer: () => ({ accessToken: `x\n${SECRET}` }),
  "bearer NUL": () => ({ accessToken: `x\0${SECRET}` }),
  "bearer above U+00FF": () => ({ accessToken: `x\u0100${SECRET}` }),
  cookie: () => ({ auth: cookieAuth(`session_token=x\r\n${SECRET}`) }),
};

describe("a credential Headers refuses", () => {
  for (const [name, credential] of Object.entries(strategies)) {
    it(`is refused without its value (${name})`, async () => {
      const api = await listen();
      const seen: unknown[] = [];
      const client = createFizzyClient({
        ...credential(),
        baseUrl: `${api.origin}/999`,
        enableRetry: false,
        hooks: {
          onRequestEnd: (_info, result) => { seen.push(result.error); },
          onOperationEnd: (_info, result) => { seen.push(result.error); },
        },
      } as Parameters<typeof createFizzyClient>[0]);

      const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("auth_required");
      expect((error as FizzyError).cause).toBeUndefined();
      // Nothing was sent, so there is no status to take for a 401.
      expect((error as FizzyError).httpStatus).toBeUndefined();
      expect(renderings(error)).not.toContain(SECRET);
      for (const e of seen) expect(renderings(e)).not.toContain(SECRET);

      // The pagination closure authenticates each next page the same way.
      const fetchPage = (client as unknown as { __fetchPage: (url: string) => Promise<Response> }).__fetchPage;
      const pageError = await fetchPage(`${api.origin}/999/boards?page=2`).then(() => null, (e: unknown) => e);
      expect(pageError).toBeInstanceOf(FizzyError);
      expect(renderings(pageError)).not.toContain(SECRET);

      expect(api.requests()).toBe(0);
    });
  }

  // Only a refused header write becomes the header error: a provider's own
  // TypeError (a failed fetch of the token, say) reaches the caller as it was.
  const failing: Record<string, () => { accessToken: () => Promise<string> } | { auth: AuthStrategy }> = {
    bearer: () => ({ accessToken: async () => { throw new TypeError("fetch failed"); } }),
    cookie: () => ({ auth: cookieAuth(async () => { throw new TypeError("fetch failed"); }) }),
  };
  for (const [name, credential] of Object.entries(failing)) {
    it(`passes a provider's own TypeError through (${name})`, async () => {
      const api = await listen();
      const client = createFizzyClient({ ...credential(), baseUrl: `${api.origin}/999`, enableRetry: false } as Parameters<typeof createFizzyClient>[0]);
      const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);
      expect(error).toBeInstanceOf(TypeError);
      expect((error as Error).message).toBe("fetch failed");
    });
  }

  it("refuses a caller's authHeader without its value in fetchAllPages", async () => {
    const api = await listen();
    const first = new Response("[]", { headers: { Link: `<${api.origin}/999/boards?page=2>; rel="next"` } });
    const error = await fetchAllPages(first, async () => [], `Bearer x\n${SECRET}`, api.origin)
      .then(() => null, (e: unknown) => e);
    expect(error).toBeInstanceOf(FizzyError);
    expect(renderings(error)).not.toContain(SECRET);
    expect(api.requests()).toBe(0);
  });

  // The strategy holds only the guarded Headers: neither a forEach callback's
  // third argument nor valueOf() hands it an unguarded one to write through.
  const throughOtherReferences: Record<string, AuthStrategy> = {
    "forEach's third argument": {
      async authenticate(headers) {
        headers.set("Cookie", "a=b");
        headers.forEach((_value, _name, parent) => parent.set("Cookie", `x\n${SECRET}`));
      },
    },
    "valueOf()": {
      async authenticate(headers) { (headers.valueOf() as Headers).set("Cookie", `x\n${SECRET}`); },
    },
  };
  for (const [name, auth] of Object.entries(throughOtherReferences)) {
    it(`is refused when written through ${name}`, async () => {
      const api = await listen();
      const client = createFizzyClient({ auth, baseUrl: `${api.origin}/999`, enableRetry: false });
      const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("auth_required");
      expect(renderings(error)).not.toContain(SECRET);
      expect(api.requests()).toBe(0);
    });
  }

  // Only the authHeader is judged in fetchAllPages: a next link Request itself
  // refuses (userinfo in the URL) keeps its own error, not an auth error.
  it("leaves a next link Request refuses to its own error in fetchAllPages", async () => {
    const api = await listen();
    const next = api.origin.replace("http://", "http://user:password@");
    const first = new Response("[]", { headers: { Link: `<${next}/999/boards?page=2>; rel="next"` } });
    const error = await fetchAllPages(first, async () => [], "Bearer good", api.origin).then(() => null, (e: unknown) => e);
    expect(error).not.toBeNull();
    expect((error as FizzyError).code).not.toBe("auth_required");
    expect(api.requests()).toBe(0);
  });

  // A provider can hand back a refused value on the retry after a 503, which
  // re-authenticates the request; that refusal must be scrubbed too.
  const turning: Record<string, (tokens: string[]) => { accessToken: () => Promise<string> } | { auth: AuthStrategy }> = {
    bearer: (tokens) => ({ accessToken: async () => tokens.shift()! }),
    cookie: (tokens) => ({ auth: cookieAuth(async () => `session_token=${tokens.shift()!}`) }),
  };
  for (const [name, credential] of Object.entries(turning)) {
    it(`is refused without its value on a retry (${name})`, async () => {
      let requests = 0;
      const server = createServer((_req, res) => {
        requests++;
        res.statusCode = 503;
        res.setHeader("Retry-After", "1");
        res.end("{}");
      });
      servers.push(server);
      await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
      const origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
      const seen: unknown[] = [];
      const client = createFizzyClient({
        ...credential(["good", `x\n${SECRET}`]),
        baseUrl: `${origin}/999`,
        hooks: {
          onRequestEnd: (_info, result) => { seen.push(result.error); },
          onOperationEnd: (_info, result) => { seen.push(result.error); },
        },
      } as Parameters<typeof createFizzyClient>[0]);

      const error = await client.boards.get("abc123").then(() => null, (e: unknown) => e);
      expect(error).toBeInstanceOf(FizzyError);
      expect((error as FizzyError).code).toBe("auth_required");
      expect(renderings(error)).not.toContain(SECRET);
      for (const e of seen) expect(renderings(e)).not.toContain(SECRET);
      expect(requests).toBe(1);
    }, 10_000);
  }
});
