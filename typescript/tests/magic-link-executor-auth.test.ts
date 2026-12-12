/**
 * MagicLinkFlow is pre-authentication bootstrap: through an app executor that
 * delegates to defaultExecutor, the client's ambient auth strategy never runs
 * on the flow's requests. Each request is marked `skipAuth`, so the only
 * credential on the wire is the flow's own cookie. Real listeners on 127.0.0.1.
 */
import { createServer, type IncomingHttpHeaders, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it } from "vitest";
import { FizzyError, MagicLinkFlow, createFizzyClient, defaultExecutor, type DefaultExecutorOptions } from "../src/index.js";
import { cookieAuth } from "../src/auth/cookie-auth.js";
import type { ExecutorRequest, RequestExecutor } from "../src/executor.js";

const SESSION = "session_token=AMBIENT-SESSION";
const TOKEN = "AMBIENT-TOKEN";

interface Hit {
  path: string;
  cookie: string | undefined;
  authorization: string | undefined;
}

const servers: Server[] = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise((r) => s.close(r))));
});

/** A Fizzy stand-in recording each request's credentials. `/redirect/...` answers 307 to the path after it. */
async function fizzy(hits: Hit[]): Promise<string> {
  const server = createServer((req, res) => {
    const headers: IncomingHttpHeaders = req.headers;
    const path = new URL(req.url ?? "/", "http://x").pathname;
    hits.push({ path, cookie: headers.cookie, authorization: headers.authorization });
    req.resume();
    req.on("end", () => {
      if (path.startsWith("/redirect/")) {
        res.writeHead(307, { Location: path.slice("/redirect".length) }).end();
      } else if (path === "/session.json") {
        res.writeHead(201, { "Content-Type": "application/json" }).end(JSON.stringify({ pending_authentication_token: "pend+1/=" }));
      } else if (path === "/session/magic_link.json") {
        res.writeHead(200, { "Content-Type": "application/json" })
          .end(JSON.stringify({ session_token: "st/1=", requires_signup_completion: true }));
      } else if (path === "/signup/completion.json") {
        res.writeHead(201).end();
      } else if (path === "/boards.json") {
        res.writeHead(200, { "Content-Type": "application/json" }).end("[]");
      } else {
        res.writeHead(404).end();
      }
    });
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

/** An app's executor: logs, then delegates to the SDK's default executor carrying an ambient credential. */
function appWrapper(baseUrl: string, credential: Pick<DefaultExecutorOptions, "accessToken" | "auth">, seen: ExecutorRequest[] = []): RequestExecutor {
  const sdk = defaultExecutor({ baseUrl, ...credential });
  return (request) => {
    seen.push(request);
    return sdk(request);
  };
}

const strategies: [string, Pick<DefaultExecutorOptions, "accessToken" | "auth">, (hit: Hit) => boolean][] = [
  ["a cookie session auth strategy", { auth: cookieAuth(SESSION) }, (hit) => hit.cookie === SESSION],
  ["a bearer token auth strategy", { accessToken: TOKEN }, (hit) => hit.authorization === `Bearer ${TOKEN}`],
];

describe.each(strategies)("MagicLinkFlow through an app wrapper over defaultExecutor with %s", (_name, credential, carriesAmbient) => {
  it("sends start with no credential and redeem with exactly the pending cookie", async () => {
    const hits: Hit[] = [];
    const baseUrl = await fizzy(hits);
    const seen: ExecutorRequest[] = [];
    const flow = new MagicLinkFlow({ baseUrl, executor: appWrapper(baseUrl, credential, seen) });

    await flow.createSession("ada@example.com");
    const redeemed = await flow.redeem("123456");
    await flow.completeSignup("Ada Lovelace", redeemed.sessionToken);

    expect(hits).toEqual([
      { path: "/session.json", cookie: undefined, authorization: undefined },
      { path: "/session/magic_link.json", cookie: "pending_authentication_token=pend%2B1%2F%3D", authorization: undefined },
      { path: "/signup/completion.json", cookie: "session_token=st%2F1%3D", authorization: undefined },
    ]);
    expect(hits.some(carriesAmbient)).toBe(false);
    expect(seen.map((r) => r.skipAuth)).toEqual([true, true, true]);
  });

  it("sends a resumed flow's redeem with exactly the pending cookie", async () => {
    const hits: Hit[] = [];
    const baseUrl = await fizzy(hits);
    const flow = MagicLinkFlow.resume("resumed", { baseUrl, executor: appWrapper(baseUrl, credential) });

    await flow.redeem("123456");

    expect(hits).toEqual([
      { path: "/session/magic_link.json", cookie: "pending_authentication_token=resumed", authorization: undefined },
    ]);
  });

  it("sends no hop for a same-origin redirect of a skipAuth request: the redeem is a write", async () => {
    const hits: Hit[] = [];
    const baseUrl = await fizzy(hits);
    const sdk = defaultExecutor({ baseUrl, ...credential });
    // The flow's redeem, sent to a path that redirects (307) to the real one.
    // A write's redirect is never followed (basecamp-sdk SPEC §13 "Redirect
    // Handling"), so no hop exists for the ambient credential to ride.
    const flow = MagicLinkFlow.resume("resumed", {
      baseUrl,
      executor: (request) => sdk({ ...request, url: request.url.replace("/session/", "/redirect/session/") }),
    });

    const error = await flow.redeem("123456").then(() => undefined, (e: unknown) => e);

    expect(error).toBeInstanceOf(FizzyError);
    expect((error as FizzyError).code).toBe("api_error");
    expect((error as FizzyError).httpStatus).toBe(307);
    expect(hits).toEqual([
      { path: "/redirect/session/magic_link.json", cookie: "pending_authentication_token=resumed", authorization: undefined },
    ]);
  });

  it("sends no Authorization a wrapper put on a skipAuth request", async () => {
    const hits: Hit[] = [];
    const baseUrl = await fizzy(hits);
    const sdk = defaultExecutor({ baseUrl, ...credential });
    const flow = MagicLinkFlow.resume("resumed", {
      baseUrl,
      executor: (request) => {
        const headers = new Headers(request.headers);
        headers.set("Authorization", "Bearer WRAPPER-ADDED");
        return sdk({ ...request, headers });
      },
    });

    await flow.redeem("123456");

    expect(hits).toEqual([
      { path: "/session/magic_link.json", cookie: "pending_authentication_token=resumed", authorization: undefined },
    ]);
  });

  it("still authenticates an ordinary generated call through the same executor", async () => {
    const hits: Hit[] = [];
    const baseUrl = await fizzy(hits);
    const seen: ExecutorRequest[] = [];
    const client = createFizzyClient({ baseUrl, executor: appWrapper(baseUrl, credential, seen) });

    await client.boards.list();

    expect(hits).toHaveLength(1);
    expect(carriesAmbient(hits[0]!)).toBe(true);
    expect(seen[0]!.skipAuth).toBe(false);
  });
});
