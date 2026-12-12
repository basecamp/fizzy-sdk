/**
 * basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted", for Fizzy's
 * bearer members (`x-fizzy-sensitive` with `bearer: true`): an access
 * token, the pending authentication token, the session token, the magic-link
 * code, a webhook's signing secret, a device's push token and a push
 * subscription's auth key.
 *
 * TypeScript's generated types are types only: an operation answers the
 * parsed JSON object, and console.log or util.inspect of a plain object shows
 * every value. Redacting one member would take a class or a non-enumerable
 * property, which would change what the object is to every caller that
 * spreads, compares or serializes it. What the SDK itself renders is held
 * here: no hook argument (and no error in its chain) and no consoleHooks line
 * carries a bearer value, on success or on failure.
 */
import { afterAll, afterEach, beforeAll, describe, expect, it } from "vitest";
import { format, inspect } from "node:util";
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";
import { createFizzyClient } from "../src/client.js";
import { chainHooks, consoleHooks, type FizzyHooks } from "../src/hooks.js";
import { FizzyError } from "../src/errors.js";

const BASE_URL = "http://localhost:9881/999";
const PUSH_TOKEN = "apns-7f3a-secret-push-token";
const ACCESS_TOKEN = "fza-7f3a-secret-access-token";
const PENDING = "pend-7f3a-secret-pending";
const SESSION = "sess-7f3a-secret-session";
const CODE = "code-7f3a-secret";
const SIGNING_SECRET = "whsec-7f3a-secret";
const AUTH_KEY = "authkey-7f3a-secret";
const SECRETS = [PUSH_TOKEN, ACCESS_TOKEN, PENDING, SESSION, CODE, SIGNING_SECRET, AUTH_KEY];

const server = setupServer();
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

/** Every rendering of an error a hook received: its string forms, and those of every error in its chain. */
function errorChain(error: unknown): string[] {
  const out: string[] = [];
  for (let e = error, depth = 0; e instanceof Error && depth < 8; e = e.cause, depth++) {
    out.push(
      String(e), e.message, e.stack ?? "", inspect(e, { depth: null }), JSON.stringify(e),
      // console.log("%o", error) shows non-enumerable properties, as showHidden does.
      format("%o", e), format("%O", e), inspect(e, { depth: null, showHidden: true }),
    );
  }
  return out;
}

describe("bearer members", () => {
  it("never reach a hook or a consoleHooks line, on success or failure", async () => {
    const seen: string[] = [];
    const record = (...args: unknown[]) => {
      for (const a of args) {
        seen.push(inspect(a, { depth: null }), JSON.stringify(a) ?? "");
        if (a instanceof Error) seen.push(...errorChain(a));
        if (a && typeof a === "object" && "error" in a) seen.push(...errorChain((a as { error?: unknown }).error));
      }
    };
    const recorder: FizzyHooks = {
      onOperationStart: record,
      onOperationEnd: record,
      onRequestStart: record,
      onRequestEnd: record,
      onRetry: record,
    };
    const lines: string[] = [];
    const line = (...a: unknown[]) => {
      lines.push(a.map(String).join(" "));
    };
    const client = createFizzyClient({
      baseUrl: BASE_URL,
      accessToken: "test-token",
      enableRetry: false,
      hooks: chainHooks(recorder, consoleHooks({ logRequests: true, logger: { log: line, warn: line, error: line } })),
    });
    let rejectDevice = false;
    server.use(
      // The device's push token goes out in the request body.
      http.post(/\/devices$/, () =>
        rejectDevice
          ? // Failure: a 422 whose body carries the token.
            HttpResponse.json({ error: "Validation failed", device: { token: PUSH_TOKEN } }, { status: 422 })
          : new HttpResponse(null, { status: 201 }),
      ),
      http.post(/\/push_subscriptions\.json$/, () =>
        HttpResponse.json({ auth_key: [`${AUTH_KEY} is invalid`.replace(AUTH_KEY, "value")], push_subscription: { auth_key: AUTH_KEY } }, { status: 422 }),
      ),
      http.post(/\/my\/access_tokens\.json$/, () =>
        HttpResponse.json({ id: "1", token: ACCESS_TOKEN, description: "cli", permission: "write", created_at: "2026-12-12T00:00:00Z" }, { status: 201 }),
      ),
      http.post(/\/session\.json$/, () => HttpResponse.json({ pending_authentication_token: PENDING }, { status: 201 })),
      http.post(/\/session\/magic_link\.json$/, () =>
        HttpResponse.json({ session_token: SESSION, requires_signup_completion: false }),
      ),
      http.post(/\/boards\/7\/webhooks\.json$/, () =>
        HttpResponse.json({ id: "w1", name: "hook", payload_url: "https://example.com/hook", signing_secret: SIGNING_SECRET, active: true }, { status: 201 }),
      ),
    );

    // Success: the push token goes out in the request body.
    await client.devices.register({ token: PUSH_TOKEN, platform: "apple", name: "phone" });
    // Failure: the same register rejected with a 422 that echoes the token.
    rejectDevice = true;
    const failure = await client.devices.register({ token: PUSH_TOKEN, platform: "apple" }).catch((e: unknown) => e);
    expect(failure).toBeInstanceOf(FizzyError);
    expect((failure as FizzyError).httpStatus).toBe(422);
    // The caller still holds the 422's body (retention is not rendering).
    expect((failure as FizzyError).body).toContain(PUSH_TOKEN);
    const pushFailure = await client.miscellaneous
      .createPushSubscription("u1", { endpoint: "https://push.example.com/1", p256dhKey: "p256", authKey: AUTH_KEY })
      .catch((e: unknown) => e);
    expect((pushFailure as FizzyError).httpStatus).toBe(422);
    // Answers that carry a credential: an access token, a pending
    // authentication token, a session token (for a magic-link code), a signing secret.
    expect((await client.miscellaneous.createAccessToken({ description: "cli", permission: "write" })).token).toBe(ACCESS_TOKEN);
    expect((await client.sessions.create({ emailAddress: "ada@example.com" })).pending_authentication_token).toBe(PENDING);
    expect((await client.sessions.redeemMagicLink({ code: CODE })).session_token).toBe(SESSION);
    expect((await client.webhooks.create("7", { name: "hook", url: "https://example.com/hook" })).signing_secret).toBe(SIGNING_SECRET);

    expect(seen.length).toBeGreaterThan(0);
    expect(lines.length).toBeGreaterThan(0);
    for (const secret of SECRETS) {
      expect(seen.filter((s) => s.includes(secret)), secret).toEqual([]);
      expect(lines.filter((s) => s.includes(secret)), secret).toEqual([]);
    }
  });

  it("answer a plain object, rendered as plain objects render (the documented limit)", async () => {
    server.use(
      http.post(/\/my\/access_tokens\.json$/, () =>
        HttpResponse.json({ id: "1", token: ACCESS_TOKEN, description: "cli", permission: "write", created_at: "2026-12-12T00:00:00Z" }, { status: 201 }),
      ),
    );
    const client = createFizzyClient({ baseUrl: BASE_URL, accessToken: "test-token", enableRetry: false });

    const result = await client.miscellaneous.createAccessToken({ description: "cli", permission: "write" });

    // If an operation ever answers a class instance here, give it a redacting
    // inspect and toJSON-preserving rendering, as the other SDKs' models have.
    expect(Object.getPrototypeOf(result)).toBe(Object.prototype);
    expect(result.token).toBe(ACCESS_TOKEN);
  });

  it("a 422's body is held for the caller and shown by no rendering of the error, %o and showHidden included", () => {
    const error = new FizzyError("validation", "Token is invalid", { httpStatus: 422, body: JSON.stringify({ token: [PUSH_TOKEN] }) });
    expect(error.body).toContain(PUSH_TOKEN);
    const renderings = [...errorChain(error), format("%o", { error }), inspect({ error }, { showHidden: true, depth: null }), JSON.stringify({ ...error })];
    expect(renderings.filter((s) => s.includes(PUSH_TOKEN))).toEqual([]);
    expect(Object.getOwnPropertyNames(error)).not.toContain("body");
  });
});
