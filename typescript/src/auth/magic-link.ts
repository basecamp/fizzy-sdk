/**
 * Magic-link passwordless sign-in for the Fizzy SDK.
 *
 * Fizzy's sign-in is three requests, each a generated operation:
 * 1. CreateSession (`POST /session.json`, `{email_address}`) emails a code and answers 201
 *    with the pending authentication token.
 * 2. RedeemMagicLink (`POST /session/magic_link.json`, `{code}`) exchanges the code for a
 *    session token. Fizzy reads the pending sign-in from the `pending_authentication_token`
 *    cookie, not the body, so the flow sends that cookie itself.
 * 3. CompleteSignup (`POST /signup/completion.json`, `{full_name}`) finishes a new account,
 *    when the redemption says one needs it.
 *
 * Every request goes through a client from {@link createFizzyClient}, so HTTPS enforcement,
 * body limits, error mapping and hooks are the client's own. Each step takes trailing
 * per-call request options, forwarded to the one generated call it makes (a caller
 * `Cookie` is refused like any owned header: the flow sends the cookies itself).
 *
 * With an `executor`, every call the flow makes goes through it, as a client's do. Sign-in is
 * pre-authentication bootstrap and carries none of the app's ambient auth: the flow marks
 * every {@link ExecutorRequest} `skipAuth`, so `defaultExecutor` (or an app executor
 * honouring the flag) runs no auth strategy on it, and hands the executor its own cookie in
 * the request's headers: none on createSession, the pending token on redeem, the session on
 * completeSignup. It is the flow's state, which the app's executor cannot know. Without an
 * executor, each step's client is built with only the flow's own cookie auth.
 */

import type { AuthStrategy } from "../auth-strategy.js";
import { createFizzyClient, type FizzyClient, type FizzyClientOptions } from "../client.js";
import { FizzyError } from "../errors.js";
import { assertCredentialBaseUrl, normalizeDevelopmentHttpHosts } from "../security.js";
import { CookieAuth } from "./cookie-auth.js";
import { INSPECT, redactedMember, redactedRendering, withRedactedInspect } from "../redaction.js";
import type { RequestOptions } from "../request-options.js";
import type { ExecutorRequest, RequestExecutor } from "../executor.js";

/** The cookie a pending sign-in is carried in between creating the session and redeeming the code. */
const PENDING_COOKIE = "pending_authentication_token";
/** The cookie a session token is sent back in. */
const SESSION_COOKIE = "session_token";

/**
 * A `Cookie` header value carrying one cookie, its value percent-encoded as Rack decodes it.
 */
export function cookieHeader(name: string, value: string): string {
  return `${name}=${encodeURIComponent(value)}`;
}

/** What creating a session answers. */
export interface MagicLinkRequestResult {
  /**
   * The token the pending sign-in waits on. The flow keeps it for {@link MagicLinkFlow.redeem};
   * a caller that finishes the sign-in in another process hands it to
   * {@link MagicLinkFlow.resume} there.
   */
  pendingAuthenticationToken: string;
}

/** What redeeming a code answers. */
export interface MagicLinkRedeemResult {
  /** The session token, sent back as the `session_token` cookie. */
  sessionToken: string;
  /** Whether the account is new and needs {@link MagicLinkFlow.completeSignup} before use. */
  requiresSignupCompletion: boolean;
  /** An authentication strategy that sends the session cookie, for {@link createFizzyClient}. */
  auth: AuthStrategy;
}

/**
 * Options for the magic link flow: the client options that apply before there is a credential.
 * `executor` sends the flow's requests, as {@link FizzyClientOptions.executor} does a client's.
 * `developmentHttpHosts` lets a CLI sign in to a LAN or self-hosted development Fizzy over plain
 * http, as {@link FizzyClientOptions.developmentHttpHosts} lets a client reach it: exact hosts,
 * an HTTPS exemption only, set only in development builds.
 */
export type MagicLinkFlowOptions = Pick<
  FizzyClientOptions,
  "baseUrl" | "userAgent" | "requestTimeoutMs" | "hooks" | "executor" | "developmentHttpHosts"
>;

/** Sends no credential: there is none yet when a sign-in starts. */
const noCredentials: AuthStrategy = { authenticate: async () => {} };

/**
 * Orchestrates Fizzy's magic-link sign-in.
 *
 * @example
 * ```ts
 * const flow = new MagicLinkFlow();
 *
 * // Step 1: Fizzy emails a code
 * await flow.createSession("user@example.com");
 *
 * // Step 2: the user types the code in
 * const { auth, sessionToken, requiresSignupCompletion } = await flow.redeem(code);
 * if (requiresSignupCompletion) await flow.completeSignup("Ada Lovelace", sessionToken);
 *
 * // Step 3: use the session
 * const client = createFizzyClient({ auth });
 * ```
 */
export class MagicLinkFlow {
  private readonly options: MagicLinkFlowOptions;
  #pending: string | undefined;

  /**
   * Checks the options here, not at the first step: a malformed development host, or an http
   * base URL that is neither localhost nor listed, is a usage error from the constructor. The
   * flow keeps its own copy, so a caller changing the object afterwards moves no step elsewhere.
   */
  constructor(options?: MagicLinkFlowOptions) {
    const own: MagicLinkFlowOptions = { ...(options ?? {}) };
    if (own.developmentHttpHosts !== undefined) {
      own.developmentHttpHosts = Object.freeze([...normalizeDevelopmentHttpHosts(own.developmentHttpHosts)]);
    }
    assertCredentialBaseUrl(own.baseUrl ?? "https://app.fizzy.do", normalizeDevelopmentHttpHosts(own.developmentHttpHosts));
    this.options = Object.freeze(own);
  }

  /**
   * A flow that picks up where another left off, with the pending token that one handed out
   * through {@link MagicLinkFlow.pendingToken}.
   */
  static resume(pendingToken: string, options?: MagicLinkFlowOptions): MagicLinkFlow {
    const flow = new MagicLinkFlow(options);
    flow.#pending = pendingToken;
    return flow;
  }

  /** The token the pending sign-in waits on, for a caller that finishes the flow elsewhere. */
  get pendingToken(): string | undefined {
    return this.#pending;
  }

  /** The flow as its pending token alone, `[REDACTED]` when one is held (redaction.ts). */
  toString(): string {
    return redactedRendering("MagicLinkFlow", this.toJSON());
  }

  toJSON(): { pending: string | undefined } {
    return { pending: redactedMember(this.#pending) };
  }

  [INSPECT](): string {
    return this.toString();
  }

  /**
   * Asks Fizzy to email a sign-in code to the address, and keeps the pending token its 201
   * answer carries for {@link MagicLinkFlow.redeem}.
   */
  async createSession(emailAddress: string, requestOptions?: RequestOptions): Promise<MagicLinkRequestResult> {
    const answer = await this.client(noCredentials).sessions.create({ emailAddress }, requestOptions);
    const token = answer?.pending_authentication_token;
    if (typeof token !== "string" || token === "") {
      throw new FizzyError("api_error", "No pending authentication token in the session response");
    }
    this.#pending = token;
    // util.inspect (console.log) shows the token redacted; the field reads as it is.
    return withRedactedInspect({ pendingAuthenticationToken: token }, "MagicLinkRequestResult", {
      pendingAuthenticationToken: redactedMember(token),
    });
  }

  /**
   * Sends the code back with the pending token as its cookie, and answers the session Fizzy
   * signed in. Without a pending token, from {@link MagicLinkFlow.createSession} or
   * {@link MagicLinkFlow.resume}, there is nothing to redeem against.
   */
  async redeem(code: string, requestOptions?: RequestOptions): Promise<MagicLinkRedeemResult> {
    if (!this.#pending) {
      throw new FizzyError("usage", "No sign-in is pending", {
        hint: "Call createSession first, or resume with the pending token",
      });
    }
    const pending = this.#pending;
    const pendingCookie = new CookieAuth(cookieHeader(PENDING_COOKIE, pending));
    const answer = await this.client(pendingCookie, cookieHeader(PENDING_COOKIE, pending)).sessions.redeemMagicLink({ code }, requestOptions);
    const sessionToken = answer?.session_token;
    if (typeof sessionToken !== "string" || sessionToken === "") {
      throw new FizzyError("api_error", "No session token in the magic link response");
    }
    // The sign-in redeemed is consumed; one a createSession started meanwhile is not.
    if (this.#pending === pending) this.#pending = undefined;
    const requiresSignupCompletion = answer.requires_signup_completion === true;
    const auth = new CookieAuth(cookieHeader(SESSION_COOKIE, sessionToken));
    // util.inspect (console.log) shows the token redacted; the field reads as it is.
    return withRedactedInspect({ sessionToken, requiresSignupCompletion, auth }, "MagicLinkRedeemResult", {
      sessionToken: redactedMember(sessionToken),
      requiresSignupCompletion,
      auth,
    });
  }

  /**
   * Finishes a new account's sign-up under the session token {@link MagicLinkFlow.redeem}
   * answered. Fizzy answers 201 with no body. The token is the caller's to pass, as in every
   * SDK's flow: a flow keeps no session of its own, so overlapping sign-ins cannot sign one
   * person's sign-up under another's session.
   */
  async completeSignup(fullName: string, sessionToken: string, requestOptions?: RequestOptions): Promise<void> {
    if (!sessionToken) {
      throw new FizzyError("usage", "No session to complete the sign-up under", {
        hint: "Pass the session token redeem answered",
      });
    }
    const sessionCookie = cookieHeader(SESSION_COOKIE, sessionToken);
    await this.client(new CookieAuth(sessionCookie), sessionCookie).sessions.completeSignup({ fullName }, requestOptions);
  }

  /**
   * A client for one step: on the SDK's own stack, `auth` sends the step's cookie; under an
   * app executor, each request is marked `skipAuth` and handed `cookie` in its headers instead.
   */
  private client(auth: AuthStrategy, cookie?: string): FizzyClient {
    const { executor, ...rest } = this.options;
    if (executor === undefined) return createFizzyClient({ ...rest, auth });
    return createFizzyClient({ ...rest, executor: flowExecutor(executor, cookie) });
  }
}

/**
 * Hands the app's executor each request marked `skipAuth`, with the flow's `cookie` as its
 * `Cookie` header, or none when the step has none (createSession). A caller Cookie is refused
 * before any request, so none is replaced. A non-function executor is passed through
 * unwrapped, for the client to refuse.
 */
function flowExecutor(app: RequestExecutor, cookie: string | undefined): RequestExecutor {
  if (typeof app !== "function") return app;
  const execute = (request: ExecutorRequest) => {
    const headers = new Headers(request.headers);
    if (cookie === undefined) headers.delete("Cookie");
    else headers.set("Cookie", cookie);
    return app({ ...request, headers, skipAuth: true });
  };
  return Object.assign(execute, { supportsUploadProgress: app.supportsUploadProgress === true });
}
