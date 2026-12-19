/**
 * Fizzy TypeScript SDK Client
 *
 * Creates a type-safe client for the Fizzy API using openapi-fetch.
 * Includes middleware for authentication, retry with exponential backoff,
 * ETag-based caching, and account scoping via forAccount().
 */

import createClient, { type Middleware } from "openapi-fetch";
import type { paths } from "./generated/schema.js";
import type { WirePaths } from "./wire-paths.js";
import { PATH_TO_OPERATION } from "./generated/path-mapping.js";
import type { FizzyHooks, OperationInfo, RequestInfo, RequestResult } from "./hooks.js";
import { Errors, FizzyError, isOnlyIfCachedMiss, noteCacheDirective, noteIdempotencyKey, withIdempotencyKey } from "./errors.js";
import { calculateBackoffDelay, retryConfigFor, retryDelay, sleepUnlessAborted, type RetryConfig } from "./retry.js";
import {
  Consistency,
  FRESHNESS_MODE,
  PROBE,
  isInProgressRefusal,
  isProbe,
  isUnsupportedRefusal,
  mayHaveBeenSent,
  mintIdempotencyKey,
  needsIdempotencyKey,
  requireFresh,
  type FreshAfterJar,
  type FreshTicket,
} from "./fresh-after.js";
import { assertSendable, authenticate } from "./credentials.js";
import { assertCredentialBaseUrl, normalizeDevelopmentHttpHosts, permitsCleartext } from "./security.js";
import { resolveFizzyUrl, resolverBinding, type ResolvedUrl, type ResolveUrlOptions } from "./resolve-url.js";
import { fetchOnOrigin, hasStoreValidator, markStoreValidator, refuseOffApiOrigin, wasRedirected } from "./redirect.js";
import { parseNextLink, resolveURL, isSameOrigin, resolveNextLink } from "./pagination-utils.js";
import { type AuthStrategy, bearerAuth } from "./auth-strategy.js";
import { ETagCache, type CacheEntry, type CachedPageHeaders } from "./cache/etag-cache.js";
import {
  CACHE_POLICY,
  noteRevalidation,
  observe,
  observePages,
  policyOf,
  continuesCall,
  recordedAnswer,
  talliedGet,
  untalliedSignal,
  type Observed,
  type ObservedPages,
} from "./cache/cache-policy.js";
import type { Page } from "./pagination.js";
import { CONTINUED_OPERATION, MAX_PAGES } from "./services/base.js";
import { pathParam, pathSerializerFor } from "./path-params.js";
import {
  applyRequestOptions,
  bindRequestOptions,
  markSdkClient,
  cacheStepsAside,
  callerHeaderNames,
  operationFor,
  refuseConfigureUnderExecutor,
  requestOptionsFor,
  retainSignalSources,
  withCachePolicyValue,
  withSignal,
  type RequestOptions,
} from "./request-options.js";
import {
  isIdempotent,
  isNotModified,
  mapExecutorError,
  markExecutorClient,
  retryPolicyFor,
  type ExecutorRequest,
  type RequestExecutor,
} from "./executor.js";
import { BoardsService } from "./generated/services/boards.js";
import { CardsService } from "./generated/services/cards.js";
import { ColumnsService } from "./generated/services/columns.js";
import { CommentsService } from "./generated/services/comments.js";
import { DevicesService } from "./generated/services/devices.js";
import { IdentityService } from "./generated/services/identity.js";
import { NotificationsService } from "./generated/services/notifications.js";
import { PinsService } from "./generated/services/pins.js";
import { ReactionsService } from "./generated/services/reactions.js";
import { SessionsService } from "./generated/services/sessions.js";
import { StepsService } from "./generated/services/steps.js";
import { TagsService } from "./generated/services/tags.js";
// The generated UploadsService plus the hand-written one-call upload composite.
import { UploadsService, STORAGE_HOP, type StorageHopSettings } from "./services/uploads-extensions.js";
import { UsersService } from "./generated/services/users.js";
import { WebhooksService } from "./generated/services/webhooks.js";
import { MiscellaneousService } from "./generated/services/miscellaneous.js";

// Re-export types for consumer convenience
export type { paths };

/**
 * Raw client type from openapi-fetch, over WirePaths: open enums are plain
 * strings at this layer (see wire-paths.ts for why).
 */
export type RawClient = ReturnType<typeof createClient<WirePaths>>;

/**
 * Enhanced Fizzy client with hooks support and service accessors.
 */
export interface FizzyClient extends RawClient {
  readonly raw: RawClient;
  readonly hooks?: FizzyHooks;

  /**
   * Returns a new client scoped to the given account ID.
   * The new client shares auth strategy, hooks, and settings but
   * targets a different account URL prefix.
   */
  forAccount(accountId: string): FizzyClient;

  /**
   * Resolves a Fizzy URL to the modeled read it addresses (spec/url-resolution.md),
   * offline: the kind, the generated operation and its params, or why it
   * addresses nothing this client can read. Bound to the origin and account
   * this client sends its requests to, which is the base URL's origin and its
   * account path segment (`https://app.fizzy.do/123`). Throws a `usage`
   * FizzyError only for a malformed `origins` entry.
   */
  resolveUrl(url: string, options?: ResolveUrlOptions): ResolvedUrl;

  /**
   * Cached-then-fresh over `read` (basecamp-sdk SPEC §13 "Reactive reads"):
   * `read` must pass the options it is handed to every call it makes. With
   * the ETag cache on, or an app executor (whose cache is its own), it first
   * emits the value a cache-only read gets, if any; then always the value a
   * network-only read gets, with `notModified` true when every GET of that
   * read was a revalidation. An error ends the stream after any cache
   * emission; leaving a `for await` early aborts the read in flight.
   *
   * A flagged value is what the store held when the network GET was sent:
   * usually the cache emission's, but another read through the same store
   * can refresh it between the passes. Skip the redraw only when this stream
   * rendered its cache emission and nothing else wrote the store meanwhile;
   * when unsure, render.
   *
   * @example
   * ```ts
   * let renderedCache = false;
   * for await (const { value, source, notModified } of client.observe((o) => client.boards.get(id, o))) {
   *   // storeShared: true when anything else reads through this client meanwhile.
   *   if (notModified && renderedCache && !storeShared) continue;
   *   render(value, source);
   *   renderedCache = source === "cache";
   * }
   * ```
   */
  observe<T>(read: (options: RequestOptions) => Promise<T>, options?: RequestOptions): AsyncIterable<Observed<T>>;

  /**
   * Cached-then-fresh over a whole paginated list, a page at a time
   * (basecamp-sdk SPEC §13 "Reactive reads", observePages). Pass a page
   * sibling as a closure over the continuation and the options. The cache
   * emission is the cached prefix: pages read with the cache-only policy from
   * the first until one misses, `complete` when the last of them has no
   * `next`. The network emission always follows: every page, walked with the
   * network-only policy, its `notModified` true when every page's request
   * was a revalidation, as `observe`'s is. Each pass reads at most the
   * client's page cap. An error ends the stream after any cache emission;
   * leaving a `for await` early aborts the read in flight.
   *
   * @example
   * ```ts
   * for await (const { pages, source, complete } of client.observePages((continuation, o) =>
   *   client.boards.listPage({ continuation }, o))) {
   *   render(pages.flatMap((p) => p.items), { source, complete });
   * }
   * ```
   */
  observePages<T>(
    readPage: (continuation: string | undefined, options: RequestOptions) => Promise<Page<T>>,
    options?: RequestOptions,
  ): AsyncIterable<ObservedPages<T>>;

  /**
   * The client's read-your-writes tokens (basecamp-sdk SPEC §13 "The jar's
   * handle"), for traffic the SDK does not send: `tokens()` lists the live
   * ones, `absorb(token)` adds one received elsewhere, `clear()` drops them
   * all. Shared with the client's account clients (forAccount).
   */
  readonly freshAfter: FreshAfterJar;

  readonly boards: BoardsService;
  readonly cards: CardsService;
  readonly columns: ColumnsService;
  readonly comments: CommentsService;
  readonly devices: DevicesService;
  readonly identity: IdentityService;
  readonly notifications: NotificationsService;
  readonly pins: PinsService;
  readonly reactions: ReactionsService;
  readonly sessions: SessionsService;
  readonly steps: StepsService;
  readonly tags: TagsService;
  readonly uploads: UploadsService;
  readonly users: UsersService;
  readonly webhooks: WebhooksService;
  readonly miscellaneous: MiscellaneousService;
}

/**
 * Token provider — either a static token string or an async function that returns a token.
 */
export type TokenProvider = string | (() => Promise<string>);

/**
 * Configuration options for creating a Fizzy client.
 */
export interface FizzyClientOptions {
  /** Fizzy account ID (found in your Fizzy URL) */
  accountId?: string;
  /** Bearer access token or async function that returns one */
  accessToken?: TokenProvider;
  /** Authentication strategy (alternative to accessToken for custom auth schemes) */
  auth?: AuthStrategy;
  /** Base URL override (defaults to https://app.fizzy.do) */
  baseUrl?: string;
  /** User-Agent header (defaults to fizzy-sdk-ts/VERSION (api:API_VERSION)) */
  userAgent?: string;
  /** Enable ETag-based caching (defaults to false) */
  enableCache?: boolean;
  /** Enable automatic retry on 429/503 (defaults to true) */
  enableRetry?: boolean;
  /** Request timeout in milliseconds (defaults to 30000) */
  requestTimeoutMs?: number;
  /** Hooks for observability (logging, metrics, tracing) */
  hooks?: FizzyHooks;
  /**
   * Hosts that may use plain `http://` as localhost may, so an app, CLI or
   * MCP server can reach a LAN or self-hosted development Fizzy that no
   * localhost form covers (for example `["fizzy.10.0.1.1.nip.io"]` for a
   * `baseUrl` of `http://fizzy.10.0.1.1.nip.io:3006/123`). Set it only in
   * development builds; it is read from code alone, never from the
   * environment or a config file.
   *
   * Each entry is a bare host, matched exactly and case-insensitively, on any
   * port: no scheme, port, path, userinfo or wildcard, and a listed host does
   * not admit its subdomains. A malformed entry is refused with `usage` at
   * construction. It exempts these hosts from HTTPS only, never from the
   * same-origin rule: a pagination Link, page continuation, absolute URL or
   * redirect to another host, listed or not, is refused as before, and an
   * https base never follows one down to http. Like Apple's ATS
   * `NSExceptionDomains` or Android's `network_security_config`
   * `cleartextTrafficPermitted`. Defaults to none.
   */
  developmentHttpHosts?: readonly string[];
  /**
   * The transport every service-method request to the API origin is handed
   * to: each attempt of each call, each redirect hop, each page a walk
   * follows and each page read. Receives a fully built `Request` (auth,
   * User-Agent, caller headers and `configure` already applied); read the
   * call's per-call options with `requestOptionsFor(request)`. Defaults to
   * `globalThis.fetch`, resolved per request.
   *
   * Redirects stay the SDK's: every request reaches it with
   * `redirect: "manual"`, and the SDK follows a redirect itself only while it
   * stays on the API origin, handing each hop to this transport too. Only a
   * read (GET or HEAD) is followed: a write's 3xx is a non-retryable
   * `api_error` carrying its status and request id. Not used
   * by the standalone `fetchAllPages`/`paginateAll` helpers.
   */
  fetch?: (request: Request) => Promise<Response>;
  /**
   * An app request executor (see `RequestExecutor`): every API request, each
   * page of a walk and each page read included, is handed to it as an
   * `ExecutorRequest`, exactly once. The client then adds no auth, retry,
   * ETag cache, redirect policy or `requestTimeoutMs` of its own (the
   * executor owns them), refuses a call's `configure` as `usage` before the
   * executor is called, and fires request hooks once per execute.
   * `accessToken` and `auth` become optional and are never applied to an
   * executor's requests. Not combinable with `fetch` (wrap
   * `defaultExecutor({ fetch })` instead) or `enableCache`.
   */
  executor?: RequestExecutor;
}

/**
 * The hidden option that hands a client's {@link Consistency} (its jar and
 * its API origin's key support) to the clients built from it: its account
 * clients (forAccount) and its idempotency probe. Not a public option, and
 * not reachable through the package index.
 */
const CONSISTENCY: unique symbol = Symbol("fizzy.consistency");
type InternalClientOptions = FizzyClientOptions & { [CONSISTENCY]?: Consistency };

export const VERSION = "0.6.0";
export const API_VERSION = "2026-03-01";
const DEFAULT_BASE_URL = "https://app.fizzy.do";
const DEFAULT_USER_AGENT = `fizzy-sdk-ts/${VERSION} (api:${API_VERSION})`;

/**
 * Creates a type-safe Fizzy API client with built-in middleware for:
 * - Authentication (Bearer token or Cookie session)
 * - Retry with exponential backoff (respects Retry-After header)
 * - ETag-based HTTP caching
 *
 * @example
 * ```ts
 * import { createFizzyClient } from "@37signals/fizzy";
 *
 * const client = createFizzyClient({
 *   accessToken: process.env.FIZZY_TOKEN!,
 * });
 *
 * const { data, error } = await client.GET("/boards.json");
 * ```
 */
/**
 * The server root a client's accounts hang off: the configured base URL less
 * its trailing slashes and its account segment, or the default base URL when
 * none was configured. The account segment is the path's only segment when it
 * is all digits (a Fizzy account id, as in `https://app.fizzy.do/123`), which
 * is the account every request goes to whatever `accountId` says, or else the
 * last segment when the client was given an `accountId` it spells. A base URL with no account (the server root, for identity
 * reads) keeps its path.
 */
function accountRoot(baseUrl: string | undefined, accountId: string | undefined): string {
  if (baseUrl === undefined) return DEFAULT_BASE_URL;
  // Only the path is ever trimmed, so the origin the client was built on is
  // the origin the scoped client keeps.
  const url = new URL(baseUrl);
  let path = url.pathname;
  while (path.endsWith("/")) path = path.slice(0, -1);
  const last = path.slice(path.lastIndexOf("/") + 1);
  // The segment as written may be escaped (forAccount escapes the id it
  // appends), so it is compared decoded and removed as written.
  let segment = last;
  try { segment = decodeURIComponent(last); } catch { /* not an escaped id */ }
  // A base URL that is an origin and one all-digit segment names its account,
  // as resolveUrl reads it, and that account wins over accountId for every
  // request the client sends. A longer path (a server mounted at /fizzy/123)
  // names none, so it keeps its path unless the segment spells accountId.
  const ownAccount = /^\/[0-9]+$/.test(path);
  if (ownAccount || (accountId !== undefined && segment === accountId)) {
    path = path.slice(0, -(last.length + 1));
  }
  return `${url.origin}${path}`;
}

export function createFizzyClient(options: FizzyClientOptions): FizzyClient {
  const {
    accountId,
    accessToken,
    auth,
    baseUrl: baseUrlOption,
    userAgent = DEFAULT_USER_AGENT,
    enableCache = false,
    enableRetry = true,
    requestTimeoutMs = 30000,
    hooks,
    fetch: customFetch,
    executor,
    developmentHttpHosts,
  } = options;

  if (customFetch !== undefined && typeof customFetch !== "function") {
    throw new FizzyError("usage", "'fetch' must be a function taking a Request");
  }
  // An app executor replaces the SDK's own stack, so the options that belong
  // to that stack are refused alongside it rather than silently ignored.
  if (executor !== undefined) {
    if (typeof executor !== "function") {
      throw new FizzyError("usage", "'executor' must be a function taking an ExecutorRequest");
    }
    if (customFetch !== undefined) {
      throw new FizzyError("usage", "Provide either 'executor' or 'fetch', not both", {
        hint: "The transport belongs to the default executor; wrap defaultExecutor({ fetch }) instead.",
      });
    }
    if (enableCache) {
      throw new FizzyError("usage", "'enableCache' cannot be combined with 'executor'", {
        hint: "An app executor owns caching.",
      });
    }
  }

  // Resolve base URL: if accountId provided, scope to that account
  const baseUrl = baseUrlOption ??
    (accountId !== undefined ? `${DEFAULT_BASE_URL}/${pathParam("accountId", accountId)}` : DEFAULT_BASE_URL);

  // Validate auth options: exactly one of auth or accessToken must be provided
  if (auth && accessToken) {
    throw new FizzyError("usage", "Provide either 'auth' or 'accessToken', not both");
  }
  // An app executor authenticates, so it needs neither.
  if (!auth && !accessToken && executor === undefined) {
    throw new FizzyError("usage", "Either 'auth' or 'accessToken' is required");
  }

  // Validate HTTPS (skip for localhost and listed development hosts). An empty
  // base URL is invalid too: every request's redirects are checked against its
  // origin. A malformed development host is refused here, never ignored.
  // The validated list, copied: a scoped client (forAccount) is built from this
  // copy, never from the caller's array, which it may change after construction.
  const developmentHosts = normalizeDevelopmentHttpHosts(developmentHttpHosts);
  assertCredentialBaseUrl(baseUrl, developmentHosts);
  const developmentHostList: readonly string[] = Object.freeze([...developmentHosts]);

  // The client's jar and its API origin's key support (basecamp-sdk SPEC §13
  // "Read-Your-Writes Tokens", "Idempotency Keys"), shared with its account
  // clients and its probe, never with another client.
  const consistency = (options as InternalClientOptions)[CONSISTENCY] ?? new Consistency(baseUrl);

  const hooksMiddleware = hooks ? createHooksMiddleware(hooks, executor !== undefined) : undefined;
  // Registered first, so its onResponse runs last: a read under the require
  // freshness mode fails once every other middleware (the hooks' end
  // included) has seen its answer.
  const freshnessMiddleware = createFreshnessMiddleware(baseUrl);
  let client: RawClient;
  let fetchPage: (url: string, requestOptions?: RequestOptions, operation?: OperationInfo) => Promise<Response>;

  // Caller headers and configure go only to requests on this origin (a
  // client.use() middleware may move a request elsewhere; applyRequestOptions).
  const apiOrigin = new URL(baseUrl).origin;

  if (executor) {
    // Every API request goes to the app's executor, exactly once: openapi-fetch
    // builds it, the describe middleware adds the SDK's descriptive headers
    // (no credential), and the hooks see one attempt per execute.
    client = createClient<WirePaths>({
      baseUrl,
      pathSerializer: pathSerializerFor(baseUrl),
      // A falsy rejection is boxed past openapi-fetch, which rethrows only a
      // truthy one, and unboxed by the client's methods (unboxFalsyRejections).
      fetch: (request: Request) =>
        executeOnce(executor, request, enableRetry, apiOrigin, consistency).catch((error: unknown) => {
          throw error ? error : new FalsyRejection(error);
        }),
    });
    unboxFalsyRejections(client);
    tallySettledGets(client);
    markExecutorClient(client);
    client.use(freshnessMiddleware);
    client.use(createDescribeMiddleware(userAgent, apiOrigin));
    if (hooksMiddleware) client.use(hooksMiddleware);

    // A walk's follow-up page, handed to the executor like any request. No
    // middleware sees it, so its request hooks are fired here: one execute,
    // one start and one end (the default stack's follow-up pages fire none).
    fetchPage = async (url, requestOptions, operation) => {
      refuseOffApiOrigin(url, apiOrigin);
      const send = () => {
        const request = new Request(url, {
          headers: { "User-Agent": userAgent, Accept: "application/json" },
          signal: requestOptions?.signal,
        });
        bindRequestOptions(request, requestOptions);
        return executeOnce(executor, request, enableRetry, apiOrigin, consistency, operation);
      };
      const response = await (hooksMiddleware ? hooksMiddleware.observe("GET", url, send) : send());
      requireFresh("GET", requestOptions, response, baseUrl);
      return response;
    };
  } else {
    const authStrategy: AuthStrategy = auth ?? bearerAuth(accessToken!);
    // Every request follows redirects only on the base URL's origin (see redirect.ts),
    // each hop handed to the transport. globalThis.fetch is resolved per request
    // rather than captured here, so test interceptors that patch it (MSW) apply.
    const transport: (request: Request) => Promise<Response> = customFetch ?? ((request) => globalThis.fetch(request));
    // The caller's headers and configure are applied to a copy of the request the
    // middleware built, just before each hop is sent, redirect hops included
    // (redirect.ts): the built request keeps the SDK's own headers, so a retry or
    // a redirect hop rebuilds from them, and configure sees each hop's own URL
    // and never its previous edits. The response is marked from the headers the
    // last hop actually sent, so a 504 answering a caller's only-if-cached maps
    // to cache_miss and is never retried.
    //
    // Each hop's copy also gets the jar's live tokens (a GET or HEAD on the
    // API origin, unless the call omits them), after the SDK's own headers
    // and before the caller's, so the request the middleware built (which a
    // retry rebuilds from) never carries one and an expired token never rides
    // again; the store's key and validator are read before any is set. The
    // answer is read on every attempt, whatever its status: for key support,
    // and for a token to capture (basecamp-sdk SPEC §13 "Capture", "Attach"). A probe's answer is read
    // for key support alone.
    const sendApplied = async (request: Request, requestOptions: RequestOptions | undefined): Promise<Response> => {
      bindRequestOptions(request, requestOptions);
      const probe = isProbe(requestOptions);
      let sent = request.headers;
      let ticket: FreshTicket | undefined;
      const response = await fetchOnOrigin(apiOrigin, request, transport as typeof fetch, (hop) => {
        const hopOptions = requestOptionsFor(hop);
        if (!probe) ticket = consistency.begin(hop.headers, hop.method, hopOptions, hop.url);
        const applied = applyRequestOptions(hop, hopOptions, apiOrigin);
        sent = applied.headers;
        return applied;
      });
      if (probe) consistency.observe(response, request.url);
      else consistency.end(ticket, response, request.url);
      return noteCacheDirective(sent, response);
    };
    // Every header the auth strategy writes, recorded so the ETag store keys
    // its entries on each of them, beside Authorization and Cookie
    // (basecamp-sdk SPEC §17 "Cache Key").
    const credentialNames = new Set<string>();
    const store = enableCache ? createETagStore(new ETagCache(), credentialNames) : undefined;
    // Every GET goes through the store at the point it is sent: after every
    // client middleware, so the key is derived from the request's
    // Authorization, Cookie and strategy headers as the SDK hands it on, and
    // for each retry attempt (the retry middleware sends through
    // here too). A cache-only answer is handed back unsent, so every
    // middleware's onResponse still sees it.
    //
    // Every GET attempt is recorded here toward an observe network pass, with
    // a store or without one, answered locally or sent, or failed: true only
    // for a 304 the store answered (basecamp-sdk SPEC §13 "Reactive reads").
    const sendThroughStore = async (request: Request, requestOptions: RequestOptions | undefined): Promise<Response> => {
      if (request.method.toUpperCase() !== "GET") return sendApplied(request, requestOptions);
      try {
        const { response, revalidated } = store
          ? await store.send(request, requestOptions, (sent) => sendApplied(sent, requestOptions))
          : { response: await sendApplied(request, requestOptions), revalidated: false };
        noteRevalidation(requestOptions, request, revalidated);
        return recordedAnswer(request, response, revalidated);
      } catch (error) {
        noteRevalidation(requestOptions, request, false);
        throw error;
      }
    };

    // The client's idempotency probe (basecamp-sdk SPEC §13 "Probe on
    // ambiguity"): one GetMyIdentity through the same stack, on a client
    // scoped to the server root (identity is not account-scoped) and sharing
    // this client's state, carrying no caller header, no key and no token,
    // sent once, its answer read for key support alone. Its status, body and
    // any failure are discarded. Built on first use.
    let probeClient: FizzyClient | undefined;
    const probeSupport = async (signal: AbortSignal): Promise<void> => {
      try {
        probeClient ??= createFizzyClient({
          ...options,
          accountId: undefined,
          baseUrl: accountRoot(baseUrlOption, accountId),
          developmentHttpHosts: developmentHostList,
          enableRetry: false,
          enableCache: false,
          [CONSISTENCY]: consistency,
        } as InternalClientOptions);
        await probeClient.identity.me({ values: { [FRESHNESS_MODE]: "omit", [PROBE]: true }, signal });
      } catch {
        // Only its headers count.
      }
    };

    // A keyed create (basecamp-sdk SPEC §13 "Idempotency Keys", §7 Gate 2):
    // every POST of a generated operation that is not idempotent. Its key is
    // the caller's, sent as given, or one minted here, once per call, before
    // the first attempt; every attempt of the call carries it. It is resent
    // only while the API origin honours keys, read at each decision, under
    // the operation's declared retry block: its statuses, a 409
    // idempotency_in_progress, and a lost answer (after one probe while
    // support is unknown). The retry middleware gives these POSTs one attempt
    // and leaves their attempts to this loop, beneath it, where a lost answer
    // can be seen. A minted key refused as unsupported is sent once more
    // without it, never retried.
    const sendKeyed = async (request: Request, requestOptions: RequestOptions | undefined, operation: string): Promise<Response> => {
      const callerKey = callerIdempotencyKey(requestOptions) ?? request.headers.get("Idempotency-Key") ?? undefined;
      const minted = callerKey === undefined;
      if (minted) request.headers.set("Idempotency-Key", mintIdempotencyKey());
      const key = callerKey ?? request.headers.get("Idempotency-Key")!;
      const body = request.body ? await request.clone().arrayBuffer() : null;
      const config = retryConfigFor(operation);
      const maxAttempts = enableRetry ? config.maxAttempts : 1;
      // The caller's cancellation passes as it is, as it does on any call: a
      // typed call's signal, or a raw call's, which reaches request.signal
      // with its own reason where the client's timeout carries its marked one.
      const cancelled = (): boolean => requestOptions?.signal?.aborted === true || abortedByCaller(request.signal);

      const rebuild = async (attempt: number, keyless: boolean): Promise<Request> => {
        const headers = new Headers(request.headers);
        if (attempt > 0) headers.set("X-Retry-Attempt", String(attempt));
        if (keyless) headers.delete("Idempotency-Key");
        await authenticate(authStrategy, headers, credentialNames);
        for (const name of DESCRIPTIVE_HEADERS) {
          const value = request.headers.get(name);
          if (value === null) headers.delete(name);
          else headers.set(name, value);
        }
        return new Request(request.url, { method: request.method, headers, body, signal: request.signal });
      };
      const wait = async (delay: number, attempt: number, cause: Error): Promise<void> => {
        if (hooks?.onRetry) {
          try {
            hooks.onRetry({ method: request.method, url: request.url, attempt: attempt + 1 }, attempt + 1, cause, delay);
          } catch { /* hooks must not interrupt */ }
        }
        try {
          await sleepUnlessAborted(delay, request.signal);
        } catch (reason) {
          throw cancelled() ? reason : keyedTransportError(reason, key);
        }
      };

      let probed = false;
      let current = request;
      for (let attempt = 0; ; attempt++) {
        let response: Response;
        try {
          response = await sendApplied(current, requestOptions);
        } catch (error) {
          if (cancelled()) throw error;
          // The SDK's own refusal (a write's redirect) is an answer.
          if (error instanceof FizzyError) throw withIdempotencyKey(error, key);
          // A lost answer may be resent; a failure to connect, or the call's
          // own time spent (the client's timeout), is not.
          const resendable = mayHaveBeenSent(error) && !request.signal.aborted && attempt < maxAttempts - 1;
          if (resendable && consistency.support === "unknown" && !probed) {
            probed = true;
            // Under the create's own signal: a cancellation ends the wait.
            await probeSupport(request.signal);
            if (cancelled()) throw requestOptions?.signal?.aborted ? requestOptions.signal.reason : request.signal.reason;
          }
          if (!resendable || !consistency.honoured) throw keyedTransportError(error, key);
          await wait(calculateBackoffDelay(config, attempt), attempt, error instanceof Error ? error : new Error(String(error)));
          current = await rebuild(attempt + 1, false);
          continue;
        }
        if (minted && await isUnsupportedRefusal(response)) {
          void response.body?.cancel().catch(() => {});
          return sendApplied(await rebuild(0, true), requestOptions);
        }
        const retry = attempt < maxAttempts - 1 && !isOnlyIfCachedMiss(response) && consistency.honoured &&
          (config.retryOn.includes(response.status) || await isInProgressRefusal(response));
        if (!retry) return noteIdempotencyKey(response, key);
        const delay = retryDelay(response, config, attempt, true);
        void response.body?.cancel().catch(() => {});
        await wait(delay, attempt, new Error(`HTTP ${response.status}: ${response.statusText || "Request failed"}`));
        current = await rebuild(attempt + 1, false);
      }
    };

    const sendWithOptions = (request: Request): Promise<Response> => {
      const requestOptions = requestOptionsFor(request);
      if (request.method.toUpperCase() === "POST") {
        // The operation the generated call bound, else the one its path maps
        // to (a raw call's).
        const operation = operationFor(request)?.operation || PATH_TO_OPERATION[`POST:${normalizeUrlPath(request.url)}`];
        if (needsIdempotencyKey("POST", operation)) return sendKeyed(request, requestOptions, operation!);
      }
      return sendThroughStore(request, requestOptions);
    };
    client = createClient<WirePaths>({ baseUrl, fetch: sendWithOptions, pathSerializer: pathSerializerFor(baseUrl) });
    tallySettledGets(client);
    if (store) markRawCallerHeaders(client);

    // Apply middleware in order: freshness first (its onResponse runs last),
    // then auth, then hooks, then retry (the ETag store and the keyed-create
    // loop sit beneath them all, in the client's fetch)
    client.use(freshnessMiddleware);
    client.use(createAuthMiddleware(authStrategy, userAgent, requestTimeoutMs, apiOrigin, credentialNames));

    if (hooksMiddleware) {
      client.use(hooksMiddleware);
    }

    if (enableRetry) {
      // A retry that throws (a refused redirect) skips the later middlewares'
      // onResponse, and openapi-fetch's onError covers only the first fetch, so the
      // hooks middleware hears of it from here.
      client.use(createRetryMiddleware(sendThroughStore, hooks, authStrategy, hooksMiddleware?.reportFailure, credentialNames));
    }


    // Authenticated fetchPage closure for a walk's follow-up pages: the call's
    // options (headers, configure, values, signal) reach every page, and with
    // the ETag store on, each page goes through it under the call's cache
    // policy, as the first page did.
    fetchPage = async (url: string, requestOptions?: RequestOptions): Promise<Response> => {
      refuseOffApiOrigin(url, apiOrigin);
      const headers = new Headers();
      await authenticate(authStrategy, headers, credentialNames);
      // The SDK's own headers go on after the strategy's, whose are the
      // credentials.
      headers.set("User-Agent", userAgent);
      headers.set("Accept", "application/json");
      const request = new Request(url, { headers, signal: requestOptions?.signal });
      const response = await sendThroughStore(request, requestOptions);
      requireFresh("GET", requestOptions, response, baseUrl);
      return response;
    };
  }

  const enhancedClient = client as FizzyClient;
  Object.defineProperty(enhancedClient, "raw", {
    value: client,
    writable: false,
    enumerable: false,
  });
  Object.defineProperty(enhancedClient, "hooks", {
    value: hooks,
    writable: false,
    enumerable: false,
  });

  // forAccount: creates a new client scoped to a different account, on the
  // same server. The root is the configured base URL (less the account it was
  // scoped to), so a client on a development or self-hosted Fizzy never sends
  // its credential to the default host.
  Object.defineProperty(enhancedClient, "forAccount", {
    value: (newAccountId: string) => {
      // The account client shares this client's jar and key support
      // (basecamp-sdk SPEC §13 "The jar."): one identity on one origin.
      return createFizzyClient({
        ...options,
        developmentHttpHosts: developmentHostList,
        accountId: newAccountId,
        baseUrl: `${accountRoot(baseUrlOption, accountId)}/${pathParam("accountId", newAccountId)}`,
        [CONSISTENCY]: consistency,
      } as InternalClientOptions);
    },
    writable: false,
    enumerable: false,
  });

  // The jar's handle: a frozen view, so a caller can't swap its methods.
  const jar = consistency.jar;
  Object.defineProperty(enhancedClient, "freshAfter", {
    value: Object.freeze({
      tokens: () => jar.tokens(),
      absorb: (token: string) => jar.absorb(token),
      clear: () => jar.clear(),
    }) satisfies FreshAfterJar,
    writable: false,
    enumerable: false,
  });

  // resolveUrl: bound to the base URL requests are sent with, so a resolved
  // reference names this client's own origin and account.
  const resolverBound = resolverBinding(baseUrl);
  Object.defineProperty(enhancedClient, "resolveUrl", {
    value: (url: string, resolveOptions?: ResolveUrlOptions) => resolveFizzyUrl(resolverBound, url, resolveOptions),
    writable: false,
    enumerable: false,
  });

  // Reactive reads: a cache pass only where something local can answer one
  // (the ETag store, or the app executor's own cache).
  const hasCache = executor !== undefined || enableCache;
  Object.defineProperty(enhancedClient, "observe", {
    value: <T>(read: (options: RequestOptions) => Promise<T>, observeOptions?: RequestOptions) =>
      observe(read, observeOptions, hasCache),
    writable: false,
    enumerable: false,
  });
  Object.defineProperty(enhancedClient, "observePages", {
    value: <T>(
      readPage: (continuation: string | undefined, options: RequestOptions) => Promise<Page<T>>,
      observeOptions?: RequestOptions,
    ) => observePages(readPage, observeOptions, hasCache, MAX_PAGES),
    writable: false,
    enumerable: false,
  });

  // Lazy-initialized service cache
  const serviceCache: Record<string, unknown> = {};

  const defineService = <T>(name: string, factory: () => T) => {
    Object.defineProperty(enhancedClient, name, {
      get() {
        return (serviceCache[name] ??= factory()) as T;
      },
      enumerable: true,
      configurable: false,
    });
  };

  // Expose fetchPage and hooks for service internals
  (enhancedClient as unknown as Record<string, unknown>).__fetchPage = fetchPage;
  // A service over this client applies a call's headers and configure.
  markSdkClient(enhancedClient);
  (enhancedClient as unknown as Record<string, unknown>).__hooks = hooks;
  // What uploads.upload's storage PUT needs: it goes on no transport of this
  // client's, so it takes the User-Agent, the retry setting and the plain-HTTP
  // policy from here: the cleartext predicate the base URL was checked with
  // (assertCredentialBaseUrl), over this client's development hosts.
  const storageHop: StorageHopSettings = {
    userAgent,
    enableRetry,
    allowsPlainHttp: (url) => permitsCleartext(url, developmentHosts),
  };
  Object.defineProperty(enhancedClient, STORAGE_HOP, { value: storageHop, writable: false, enumerable: false });

  // Register all generated services as lazy accessors
  // Every service receives baseUrl: a page sibling checks a caller-held
  // continuation against the configured origin before sending it.
  registerServices(defineService, enhancedClient, fetchPage, baseUrl, hooks);

  return enhancedClient;
}

// =============================================================================
// Auth Middleware
// =============================================================================

/**
 * The reasons the client's own request timeout aborted with. Each is the
 * AbortError `controller.abort()` would give, so what a timed-out call throws
 * is unchanged; a keyed create reads membership to tell its own timeout (a
 * network error carrying its key) from the caller's abort (rethrown as is).
 */
const TIMEOUT_REASONS = new WeakSet<object>();

function timeoutReason(): DOMException {
  const reason = new DOMException("This operation was aborted", "AbortError");
  TIMEOUT_REASONS.add(reason);
  return reason;
}

/** Whether a request's signal was aborted by something other than the client's own timeout: the caller. */
function abortedByCaller(signal: AbortSignal): boolean {
  const reason: unknown = signal.reason;
  return signal.aborted && !(typeof reason === "object" && reason !== null && TIMEOUT_REASONS.has(reason));
}

function createAuthMiddleware(
  authStrategy: AuthStrategy,
  userAgent: string,
  requestTimeoutMs: number,
  apiOrigin: string,
  credentialNames?: Set<string>,
): Middleware {
  return {
    async onRequest({ request }) {
      // Before the credential is fetched or set: a raw call's per-call baseUrl
      // can name any origin, and the credential goes to the API origin only.
      refuseOffApiOrigin(request.url, apiOrigin);
      // The request's own Content-Type, read before the strategy can write
      // one: the strategy's are the credentials, and the SDK's headers go on
      // after it.
      const contentType = request.headers.get("Content-Type");
      await authenticate(authStrategy, request.headers, credentialNames);
      request.headers.set("User-Agent", userAgent);
      request.headers.set("Content-Type", contentType ?? "application/json");
      request.headers.set("Accept", "application/json");

      const controller = new AbortController();
      setTimeout(() => controller.abort(timeoutReason()), requestTimeoutMs);
      if (request.signal) {
        // A signal already aborted fires no event: carry it over now.
        if (request.signal.aborted) {
          controller.abort(request.signal.reason);
        } else {
          const caller = request.signal;
          caller.addEventListener("abort", () => controller.abort(caller.reason), {
            once: true,
          });
        }
      }

      // The caller's abort reaches the controller through request.signal,
      // which follows the caller's only weakly: hold the request it is on.
      return retainSignalSources(new Request(request.url, {
        method: request.method,
        headers: request.headers,
        body: request.body,
        signal: controller.signal,
        duplex: request.body ? "half" : undefined,
      } as RequestInit), request);
    },
  };
}

// =============================================================================
// The app executor's send path
// =============================================================================

/**
 * The descriptive half of the auth middleware, for an executor client: no
 * credential. A request off the API origin is refused here, before the app's
 * executor (which authenticates) ever sees it, as the auth middleware refuses
 * it on the default stack.
 */
function createDescribeMiddleware(userAgent: string, apiOrigin: string): Middleware {
  return {
    async onRequest({ request }) {
      refuseOffApiOrigin(request.url, apiOrigin);
      request.headers.set("User-Agent", userAgent);
      if (!request.headers.has("Content-Type")) {
        request.headers.set("Content-Type", "application/json");
      }
      request.headers.set("Accept", "application/json");
      return undefined;
    },
  };
}

/**
 * An app executor's falsy rejection (false, 0, "", null, undefined, NaN, 0n),
 * carried past openapi-fetch: it rethrows a fetch rejection only when it is
 * truthy, and otherwise reads a response that isn't there, so the caller
 * would get a TypeError instead of the value. The client's request methods
 * and the hooks unbox it, so a caller and the hooks get the value. An app's
 * own `client.use({ onError })` middleware runs inside openapi-fetch, before
 * the unboxing, and is handed the box.
 */
class FalsyRejection {
  constructor(readonly value: unknown) {}
}

/** The value an app executor rejected with, unboxed. */
function unboxed(error: unknown): unknown {
  return error instanceof FalsyRejection ? error.value : error;
}

/** Requests a raw call set per-call headers on: caller headers, for the ETag store. */
const rawCallerHeaders = new WeakSet<Request>();

/** Marks the request it sees as carrying a raw call's caller headers. */
const CALLER_HEADERS_MARKER: Middleware = {
  onRequest({ request }) {
    rawCallerHeaders.add(request);
    return undefined;
  },
};

/**
 * Makes the raw client's GET (and `request`), in place, mark a call that sets
 * per-call headers, so the ETag store steps aside for it as for any caller
 * header (basecamp-sdk SPEC §17, step 2). The marker runs last of the call's
 * middleware, on the request handed to the transport. Service calls pass no
 * headers here (theirs ride in RequestOptions), so they are never marked.
 */
function markRawCallerHeaders(client: RawClient): void {
  const methods = client as unknown as Record<string, (...args: unknown[]) => Promise<unknown>>;
  const marked = (init: unknown): unknown => {
    const call = init as { headers?: Headers | unknown[] | Record<string, unknown>; middleware?: Middleware[] } | undefined;
    if (!call?.headers || !hasHeaders(call.headers)) return init;
    return { ...call, middleware: [...(call.middleware ?? []), CALLER_HEADERS_MARKER] };
  };
  const get = methods.GET!;
  methods.GET = (path, init) => get.call(client, path, marked(init));
  const request = methods.request!;
  methods.request = (method, path, init) =>
    request.call(client, method, path, String(method).toUpperCase() === "GET" ? marked(init) : init);
}

/** Whether per-call headers name any header openapi-fetch would send (it skips null and undefined values). */
function hasHeaders(headers: Headers | unknown[] | Record<string, unknown>): boolean {
  if (headers instanceof Headers) return [...headers.keys()].length > 0;
  if (Array.isArray(headers)) return headers.length > 0;
  return Object.values(headers).some((value) => value !== undefined && value !== null);
}

/** Makes each of the raw client's request methods, in place, reject with the executor's value unboxed. */
function unboxFalsyRejections(client: RawClient): void {
  const methods = client as unknown as Record<string, unknown>;
  for (const name of ["request", "GET", "PUT", "POST", "DELETE", "OPTIONS", "HEAD", "PATCH", "TRACE"]) {
    const original = methods[name];
    if (typeof original !== "function") continue;
    methods[name] = (...args: unknown[]) =>
      (original as (...a: unknown[]) => Promise<unknown>).apply(client, args).catch((error: unknown) => {
        throw unboxed(error);
      });
  }
}

/**
 * Makes the raw client's GET (and `request` given GET), in place, count
 * toward an observe network pass the GET the caller got back: the one place
 * that sees every GET a call makes through openapi-fetch, a `client.use()`
 * middleware's own answer included (talliedGet). Its signal is the one the
 * call's options carry, which keys the pass; the verdict is this call's own.
 */
function tallySettledGets(client: RawClient): void {
  const methods = client as unknown as Record<string, unknown>;
  type Init = { signal?: AbortSignal | null; middleware?: Middleware[] } | undefined;
  const wrap = (name: string, initAt: number, isGet: (args: unknown[]) => boolean): void => {
    const original = methods[name] as ((...a: unknown[]) => Promise<{ response: Response }>) | undefined;
    if (typeof original !== "function") return;
    methods[name] = async (...args: unknown[]) => {
      const init = args[initAt] as Init;
      const call = isGet(args) ? talliedGet(init?.signal ?? undefined) : undefined;
      if (!call) return original.apply(client, args);
      const tagged = [...args];
      tagged[initAt] = { ...init, middleware: [...(init?.middleware ?? []), call.middleware] };
      let response: Response | undefined;
      try {
        const result = await original.apply(client, tagged);
        response = result.response;
        return result;
      } finally {
        call.settle(response);
      }
    };
  };
  wrap("GET", 1, () => true);
  wrap("request", 2, (args) => String(args[0]).toUpperCase() === "GET");
}

/** A credential never reaches an app executor (none is set on its client; this is the backstop). */
const NOT_FOR_EXECUTOR = ["authorization", "cookie"];

/**
 * The hooks middleware's bookkeeping id, kept on the request between its
 * start and end hooks. It is the SDK's, not a header the app asked to send,
 * so it is dropped unless the caller sent that name itself. (The retry
 * middleware's X-Request-Id and X-Retry-Attempt are never set on an
 * executor client, which installs no retry middleware, so a caller's
 * X-Request-Id passes through.)
 */
const HOOKS_REQUEST_ID = "x-sdk-request-id";

/** An executor's frozen options for a call made without any. */
const EMPTY_OPTIONS: RequestOptions = Object.freeze({});

/** The operation a request no service bound (a raw `client.GET`), from its path. */
function operationFromUrl(method: string, url: string): OperationInfo {
  const name = PATH_TO_OPERATION[`${method}:${normalizeUrlPath(url)}`] ?? "";
  return { service: "", operation: name, resourceType: "", isMutation: !(method === "GET" || method === "HEAD") };
}

/**
 * Hands one SDK-built request to the app executor, exactly once: refuses
 * `configure` as `usage` before execute, applies the caller's headers (and
 * the cache policy's Cache-Control, on a GET), maps
 * a throw (only the seam's typed outcomes; anything else reaches the caller as
 * the same instance), checks the status, and marks an only-if-cached 504.
 */
async function executeOnce(
  executor: RequestExecutor,
  request: Request,
  enableRetry: boolean,
  apiOrigin: string,
  consistency: Consistency,
  operation?: OperationInfo,
): Promise<Response> {
  const options = requestOptionsFor(request);
  refuseConfigureUnderExecutor(options);
  const op = operation ?? operationFor(request) ?? operationFromUrl(request.method.toUpperCase(), request.url);
  // The jar's tokens go on after the SDK's own headers and before the
  // caller's (applyRequestOptions); so does a minted key, which a caller's
  // Idempotency-Key replaces (basecamp-sdk SPEC §13). This request is handed
  // to the executor once, never rebuilt, so setting them on it is safe.
  const ticket = consistency.begin(request.headers, request.method, options, request.url);
  const keyed = needsIdempotencyKey(request.method, op.operation);
  const callerKey = keyed ? callerIdempotencyKey(options) ?? request.headers.get("Idempotency-Key") ?? undefined : undefined;
  const minted = keyed && callerKey === undefined;
  if (minted) request.headers.set("Idempotency-Key", mintIdempotencyKey());
  let key = keyed ? callerKey ?? request.headers.get("Idempotency-Key")! : undefined;
  const prepared = applyRequestOptions(request, options, apiOrigin);
  const method = prepared.method.toUpperCase();
  const url = prepared.url;
  const headers = new Headers(prepared.headers);
  for (const name of NOT_FOR_EXECUTOR) headers.delete(name);
  if (!callerHeaderNames(options).some((name) => name.toLowerCase() === HOOKS_REQUEST_ID)) {
    headers.delete(HOOKS_REQUEST_ID);
  }
  // A keyed create is safe to resend once the origin honours keys, read as
  // the request is built (basecamp-sdk SPEC §13 "Retry"): its policy is then
  // its declared retry block, and an executor that resends must resend the
  // same key.
  const idempotent = isIdempotent(method, op.operation) || (keyed && consistency.honoured);
  // The call's signal: a generated call's rides its request options; a raw
  // call (client.raw) has none there, and openapi-fetch put its
  // RequestInit.signal on the Request, whose signal follows it. Inside an
  // observe network pass the executor gets a signal of its own, so a client
  // it calls with these options is not counted toward the pass.
  const signal = untalliedSignal(options?.signal ?? request.signal);
  const policy = retryPolicyFor(op.operation, idempotent);
  let body: ExecutorRequest["body"] = null;
  if (prepared.body !== null) {
    const bytes = new Uint8Array(await prepared.arrayBuffer());
    body = { source: bytes, length: bytes.byteLength, contentType: headers.get("Content-Type") ?? "application/json" };
  }
  const callOptions =
    method !== "GET" && options?.values !== undefined && CACHE_POLICY in options.values
      && options.values[CACHE_POLICY] !== "default"
      ? withCachePolicyValue(options, CACHE_POLICY, "default")
      : options ?? EMPTY_OPTIONS;
  const executorRequest: ExecutorRequest = {
    operation: op,
    method,
    url,
    headers,
    body,
    idempotent,
    // Generated operations are authenticated; only MagicLinkFlow marks its own.
    skipAuth: false,
    // What the default stack would run under this client's settings: with
    // retry disabled, a single attempt.
    retryPolicy: enableRetry ? policy : Object.freeze({ ...policy, maxAttempts: 1 }),
    // The call's frozen snapshot, never the caller's object. The cache policy
    // applies to GETs only: on any other method the executor gets default in
    // place of the caller's, so a mutation is always sent (basecamp-sdk SPEC
    // §13 "Cache Policy and Reactive Reads").
    requestOptions: options?.signal && signal && signal !== options.signal ? withSignal(callOptions, signal) : callOptions,
    signal,
  };

  const execute = async (handed: ExecutorRequest): Promise<Response> => {
    let response: unknown;
    let refusal: FizzyError | undefined;
    try {
      response = await executor(handed);
      if (!(response instanceof Response)) {
        // The SDK's own refusal, not the executor's throw: a network error, so
        // it is not passed through as the app's error below.
        const defect = new TypeError("the request executor resolved to something other than a Response");
        throw (refusal = Errors.network(`The request executor failed to send the request: ${defect.message}`, defect));
      }
      // A final status only: a 1xx is interim, and anything outside 100 to 599
      // is no HTTP status. Either is a defect in the executor.
      const status = response.status;
      if (!Number.isInteger(status) || status < 200 || status > 599) {
        throw new FizzyError(
          "usage",
          `The request executor returned status ${status}; an executor returns a final status, an integer from 200 to 599`,
        );
      }
    } catch (error) {
      if (method === "GET") noteRevalidation(options, request, false);
      const mapped = mapExecutorError(error, signal);
      const sentKey = method === "POST" ? handed.headers.get("Idempotency-Key") : null;
      // The SDK's own network error (a timeout it mapped, its refusal of a
      // non-Response) on a keyed create is its lost response: it carries the
      // key and is not retryable, as on the default stack. The app's own
      // errors pass as they are.
      if (sentKey && (mapped !== error || mapped === refusal) && mapped instanceof FizzyError && mapped.code === "network") {
        throw new FizzyError("network", mapped.message, {
          retryable: false,
          hint: "The create may or may not have happened: check, or resend it under the same Idempotency-Key",
          cause: mapped.cause instanceof Error ? mapped.cause : undefined,
          idempotencyKey: sentKey,
        });
      }
      throw withIdempotencyKey(mapped, sentKey);
    }
    // A Response built by hand has no url; it came from where it was sent.
    if (!response.url) Object.defineProperty(response, "url", { value: url });
    return response;
  };

  let response = await execute(executorRequest);
  // Read before anything decodes it, whatever its status (basecamp-sdk SPEC
  // §13 "Through the executor seam"). A GET's 2xx the executor revalidated
  // replays a stored response's headers: it withdraws no key support.
  consistency.end(ticket, response, url, executorRevalidated(method, response));
  if (minted && await isUnsupportedRefusal(response)) {
    // A new request, not a retry: handed to the executor once more without
    // the key, never retried itself.
    void response.body?.cancel().catch(() => {});
    const keyless = new Headers(headers);
    keyless.delete("Idempotency-Key");
    key = undefined;
    const resendTicket = consistency.begin(new Headers(), method, options, url);
    response = await execute({
      ...executorRequest,
      headers: keyless,
      idempotent: false,
      retryPolicy: Object.freeze({ ...retryPolicyFor(op.operation, false), maxAttempts: 1 }),
    });
    consistency.end(resendTicket, response, url);
  }
  noteIdempotencyKey(response, key);
  // The executor's notModified (basecamp-sdk SPEC §13 "Revalidated
  // responses"), read on a GET answered 2xx only (executorRevalidated):
  // observe's tally counts every GET execute.
  if (method !== "GET") return noteCacheDirective(headers, response);
  const revalidated = executorRevalidated(method, response);
  noteRevalidation(options, request, revalidated);
  return recordedAnswer(request, noteCacheDirective(headers, response), revalidated);
}

/**
 * Whether an app executor's answer to one call is a revalidation: a GET
 * answered 2xx and marked with markNotModified. Read per call, from the
 * call's own method, so a marked response an executor hands back again for a
 * mutation is no revalidation there.
 */
function executorRevalidated(method: string, response: Response): boolean {
  return method.toUpperCase() === "GET" && response.ok && isNotModified(response);
}

// =============================================================================
// Hooks Middleware
// =============================================================================

interface RequestTiming {
  startTime: number;
  attempt: number;
}

let requestIdCounter = 0;

/**
 * A request's end, from the response it got. On an executor client an
 * executor's revalidation (executorRevalidated, read from this call's
 * method) is reported as fromCache, as the store's 304 is.
 */
function answeredResult(startTime: number | undefined, method: string, response: Response, onExecutor: boolean): RequestResult {
  return {
    statusCode: response.status,
    durationMs: startTime === undefined ? 0 : Math.round(performance.now() - startTime),
    fromCache: (onExecutor && executorRevalidated(method, response)) ||
      response.headers.get("X-From-Cache") === "1" || response.status === 304,
  };
}

/** A request's end without a response (a refused redirect, a transport failure, a cancellation). */
function failedResult(startTime: number | undefined, reported: unknown): RequestResult {
  const error = unboxed(reported);
  return {
    statusCode: 0,
    durationMs: startTime === undefined ? 0 : Math.round(performance.now() - startTime),
    fromCache: false,
    // The hooks' result types it Error: a thrown non-Error value reaches
    // them as an Error carrying it as cause (the caller gets the value).
    error: error instanceof Error ? error : new Error("The request failed with a non-Error value", { cause: error }),
  };
}

/** Observes one request no middleware sees: started, then ended whether it answers or throws. */
type RequestObserver = (method: string, url: string, send: () => Promise<Response>) => Promise<Response>;

function createHooksMiddleware(hooks: FizzyHooks, onExecutor: boolean): Middleware & { reportFailure: FailureReporter; observe: RequestObserver } {
  const timings = new Map<string, RequestTiming>();

  const start = (info: RequestInfo): void => {
    try { hooks.onRequestStart?.(info); } catch { /* hooks must not interrupt */ }
  };
  const end = (info: RequestInfo, result: RequestResult): void => {
    try { hooks.onRequestEnd?.(info, result); } catch { /* hooks must not interrupt */ }
  };

  // A request that ended without a response (a refused redirect, a transport
  // failure) still ends: report it, and drop its timing.
  const reportFailure: FailureReporter = ({ request, error: reported }) => {
    const requestId = request.headers.get("X-SDK-Request-Id") ?? "";
    const timing = timings.get(requestId);
    timings.delete(requestId);
    end({ method: request.method, url: request.url, attempt: timing?.attempt ?? 1 }, failedResult(timing?.startTime, reported));
  };

  // A walk's follow-up page under an executor is one execute of its own, so
  // it gets its own pair (attempt 1); what it throws, cancellation included,
  // ends it and reaches the caller unchanged.
  const observe: RequestObserver = async (method, url, send) => {
    const info: RequestInfo = { method, url, attempt: 1 };
    const startTime = performance.now();
    start(info);
    let response: Response;
    try {
      response = await send();
    } catch (error) {
      end(info, failedResult(startTime, error));
      throw error;
    }
    end(info, answeredResult(startTime, method, response, onExecutor));
    return response;
  };

  return {
    async onRequest({ request }) {
      const requestId = `${++requestIdCounter}`;
      request.headers.set("X-SDK-Request-Id", requestId);

      const attemptHeader = request.headers.get("X-Retry-Attempt");
      const attempt = attemptHeader ? parseInt(attemptHeader, 10) + 1 : 1;

      timings.set(requestId, { startTime: performance.now(), attempt });
      start({ method: request.method, url: request.url, attempt });
      return request;
    },

    async onResponse({ request, response }) {
      const requestId = request.headers.get("X-SDK-Request-Id") ?? "";
      const timing = timings.get(requestId);
      timings.delete(requestId);
      end({ method: request.method, url: request.url, attempt: timing?.attempt ?? 1 }, answeredResult(timing?.startTime, request.method, response, onExecutor));
      return response;
    },

    onError: reportFailure,
    reportFailure,
    observe,
  };
}

// =============================================================================
// Cache Middleware (ETag-based)
// =============================================================================

/** The Link and X-Total-Count a response carries (Headers reads are case-insensitive). */
function pageHeadersOf(headers: Headers): CachedPageHeaders {
  const link = headers.get("Link");
  const totalCount = headers.get("X-Total-Count");
  return {
    ...(link !== null ? { link } : {}),
    ...(totalCount !== null ? { totalCount } : {}),
  };
}

/** Statuses that say a stored entry is no longer the caller's to read (basecamp-sdk SPEC §17). */
const EVICTING_STATUSES = new Set([401, 403, 404, 410]);

/**
 * Whether `response` reports a final URL other than `requestUrl` (fragments
 * aside, which a response URL never carries). An empty url says nothing.
 */
function answeredElsewhere(response: Response, requestUrl: string): boolean {
  if (!response.url) return false;
  const strip = (url: string) => url.split("#")[0];
  return strip(response.url) !== strip(requestUrl);
}

/**
 * Throws the cancellation a local answer would otherwise hide: the call's
 * signal, then the request's own (the SDK's timeout, or a signal a client
 * middleware put on it), as fetch would have rejected with either.
 */
function throwIfCancelled(request: Request, options: RequestOptions | undefined): void {
  options?.signal?.throwIfAborted();
  request.signal.throwIfAborted();
}

/** The SDK's ETag store, at the one point every GET is sent from. */
interface ETagStore {
  /**
   * Sends one GET through the store: the first request of a call, each
   * retry attempt, each page of a walk and each page read. `request` is the
   * request as it goes to the transport (auth, every client middleware and
   * any retry's re-authentication applied), so the key and the validator are
   * derived per attempt from its Authorization, Cookie and strategy headers. Answers a
   * cache-only read from the store (or as a miss) without sending, else
   * revalidates and records. `send` applies the call's options and sends.
   */
  send(request: Request, options: RequestOptions | undefined, send: (request: Request) => Promise<Response>): Promise<StoreAnswer>;
}

/**
 * What the store answered one GET with, and whether that answer is a 304 the
 * store answered to its own validator, served from its entry: the one
 * revalidation an observe network pass counts on the default stack.
 */
interface StoreAnswer {
  response: Response;
  revalidated: boolean;
}

/**
 * The ETag store (basecamp-sdk SPEC §17, §13 "Cache Policy and Reactive
 * Reads"). Entries are keyed by URL plus a hash of the credentials the SDK
 * sees on the request: `Authorization`, `Cookie`, and any other header the
 * client's auth strategy has set, each by name and value, so two identities,
 * a bearer token and a cookie session among them, never share an entry. A
 * header added below the SDK (by the transport, say) that the strategy never
 * set is not part of the key.
 */
function createETagStore(cache: ETagCache, credentialNames: ReadonlySet<string>): ETagStore {
  /** Authorization, Cookie and the strategy's headers on the request, name and value, in a fixed order. */
  const identityOf = (headers: Headers): string | null => {
    const names = [...new Set(["authorization", "cookie", ...credentialNames])].sort();
    const identity = names
      .filter((name) => headers.has(name))
      .map((name) => `${name}:${headers.get(name)}`)
      .join("\n");
    return identity || null;
  };

  const keyFor = (request: Request): Promise<string> => cache.getCacheKey(request.url, identityOf(request.headers));

  /**
   * A stored entry as a 200, with the headers a walk reads. `revalidated` is
   * the 304 it answers, if any: its own Link and X-Total-Count win over the
   * stored ones, and its URL (the one that answered) over the stored final URL.
   */
  const stored = (entry: CacheEntry, revalidated?: Response): Response => {
    const headers = new Headers(revalidated?.headers);
    headers.set("X-From-Cache", "1");
    // A 304's Content-Length (often 0) describes no body; openapi-fetch reads
    // a "0" as no data, which would turn the stored page empty.
    headers.delete("Content-Length");
    if (!headers.has("Content-Type")) headers.set("Content-Type", "application/json");
    if (entry.headers.link !== undefined && !headers.has("Link")) headers.set("Link", entry.headers.link);
    if (entry.headers.totalCount !== undefined && !headers.has("X-Total-Count")) {
      headers.set("X-Total-Count", entry.headers.totalCount);
    }
    const response = new Response(entry.body, { status: 200, headers });
    // A constructed Response has an empty url. Keep the one that answered (or
    // the stored final URL), which a relative Link target resolves against.
    const url = revalidated?.url || entry.url;
    if (url) Object.defineProperty(response, "url", { value: url });
    return response;
  };

  /** A cache-only read the store cannot answer: a 504, as only-if-cached gets, so it maps to cache_miss. */
  const miss = (): Response =>
    noteCacheDirective(new Headers({ "Cache-Control": "only-if-cached" }), new Response(null, { status: 504 }));

  /**
   * Settles a revalidated GET's answer against the store. `entry` is the one
   * whose validator the request carried, or undefined when it carried none: a
   * 304 to a request sent without the store's validator is not the store's to
   * answer, even if an entry was stored meanwhile. A response the SDK followed
   * a redirect for, or one a custom fetch followed a redirect for itself (it
   * says so with `redirected`, or its final URL is not the requested one),
   * answers another URL than the key's: it is neither stored nor answered from the store, and it removes
   * the requested URL's entry.
   */
  const settle = async (
    cacheKey: string,
    entry: CacheEntry | undefined,
    response: Response,
    requestUrl: string,
  ): Promise<StoreAnswer> => {
    // The requested URL no longer serves its entry once it redirects, so the
    // entry is removed (whatever the target answered, an evicting status
    // included), and the target's answer is not stored under its key. A
    // redirected 304 is therefore not a revalidation the store answered.
    if (wasRedirected(response) || response.redirected || answeredElsewhere(response, requestUrl)) {
      cache.delete(cacheKey);
      return { response, revalidated: false };
    }
    // A server that says its answer predates a write this client made
    // (`Freshness: stale`, basecamp-sdk SPEC §13 "Read-Your-Writes Tokens")
    // is never stored: a stale 304 answers from the entry and writes nothing
    // back, and a stale 2xx stays out of the store, the entry held staying.
    const stale = response.headers.get("Freshness") === "stale";
    if (response.status === 304 && entry) {
      if (stale) return { response: stored(entry, response), revalidated: true };
      // A 304 may omit Link and X-Total-Count: its own value wins, else the
      // stored one. The merge (with the answering URL) is stored back so a
      // later 304 restores the latest continuation rather than an older one,
      // but only over the entry revalidated: a 200 or 304 stored since is
      // newer than this one and keeps its place, even under the same ETag.
      const pageHeaders = { ...entry.headers, ...pageHeadersOf(response.headers) };
      cache.revalidate(cacheKey, entry, response.headers.get("ETag") || entry.etag, pageHeaders, response.url || entry.url);
      // The one revalidation the store answers (basecamp-sdk SPEC §13
      // "Reactive reads"): a 304 to its own validator, served from its entry.
      return { response: stored({ ...entry, headers: pageHeaders }, response), revalidated: true };
    }
    // Anything else is a fresh answer, or none.
    if (EVICTING_STATUSES.has(response.status)) {
      cache.delete(cacheKey);
      return { response, revalidated: false };
    }
    const etag = response.ok && !stale ? response.headers.get("ETag") : null;
    if (etag) {
      const body = await response.clone().text();
      cache.set(cacheKey, etag, body, pageHeadersOf(response.headers), response.url || requestUrl);
    }
    return { response, revalidated: false };
  };

  return {
    async send(request, options, send) {
      if (request.method.toUpperCase() !== "GET") return { response: await send(request), revalidated: false };
      // The store steps aside for a call carrying caller headers or configure
      // (cacheStepsAside), or a request bringing its own conditional header
      // (a raw call's): no lookup, no validator, nothing stored, and a
      // cache-only call is a miss, unsent, since nothing local answers it
      // (basecamp-sdk SPEC §17, step 2). An If-None-Match the store set on an
      // earlier attempt is marked, and is not the caller's.
      const callerConditional = request.headers.has("If-Modified-Since") ||
        (request.headers.has("If-None-Match") && !hasStoreValidator(request));
      if (cacheStepsAside(options) || callerConditional || rawCallerHeaders.has(request)) {
        if (policyOf(options) !== "cache-only") return { response: await send(request), revalidated: false };
        throwIfCancelled(request, options);
        return { response: miss(), revalidated: false };
      }
      const cacheKey = await keyFor(request);
      // The entry is read once: the validator sent and the body and page
      // headers a 304 is answered with all come from it.
      const entry = cache.get(cacheKey);
      if (policyOf(options) === "cache-only") {
        // Answered locally, so nothing else notices a cancellation the caller
        // already made.
        throwIfCancelled(request, options);
        return { response: entry ? stored(entry) : miss(), revalidated: false };
      }
      // Set or withdrawn per attempt: a retry is built from the first
      // attempt's headers, and its re-authentication may change the key.
      if (entry) {
        request.headers.set("If-None-Match", entry.etag);
        markStoreValidator(request);
      } else if (hasStoreValidator(request)) {
        request.headers.delete("If-None-Match");
      }
      return settle(cacheKey, entry, await send(request), request.url);
    },
  };
}

// =============================================================================
// Retry Middleware
// =============================================================================

/**
 * Normalizes a URL path by replacing numeric IDs with placeholder tokens.
 * For example: /boards/456/cards/789 -> /boards/{boardId}/cards/{cardNumber}
 */
export function normalizeUrlPath(url: string): string {
  const urlObj = new URL(url);
  let path = urlObj.pathname;

  const hasJsonSuffix = path.endsWith(".json");
  if (hasJsonSuffix) {
    path = path.slice(0, -5);
  }

  const segments = path.split("/").filter(Boolean);

  const idMapping: Record<string, string> = {
    boards: "{boardId}",
    columns: "{columnId}",
    cards: "{cardNumber}",
    comments: "{commentId}",
    steps: "{stepId}",
    reactions: "{reactionId}",
    notifications: "{notificationId}",
    tags: "{tagId}",
    users: "{userId}",
    pins: "{pinId}",
    webhooks: "{webhookId}",
    sessions: "{sessionId}",
    devices: "{deviceId}",
  };

  const normalized: string[] = [];
  let prevSegment: string | null = null;
  let isFirstSegment = true;

  for (let i = 0; i < segments.length; i++) {
    const segment = segments[i]!;

    if (/^\d+$/.test(segment)) {
      if (isFirstSegment) {
        normalized.push("{accountId}");
      } else {
        const placeholder = prevSegment ? idMapping[prevSegment] : undefined;
        normalized.push(placeholder ?? "{id}");
      }
    } else {
      normalized.push(segment);
    }
    prevSegment = segment;
    isFirstSegment = false;
  }

  let normalizedPath = "/" + normalized.join("/");
  if (hasJsonSuffix) {
    normalizedPath += ".json";
  }

  return normalizedPath;
}

/**
 * The retry policy of the operation a request belongs to: the one a page
 * read's continuation names in its params (its URL need not map to any
 * route), else the one its method and path map to.
 *
 * A POST whose operation is not idempotent gets one attempt from this
 * middleware, whatever its declared block says (basecamp-sdk SPEC §7 Gate 2).
 * A create that carries an `Idempotency-Key` (every such POST of a generated
 * operation) is retried beneath the middleware, in the client's fetch, under
 * that block only while the API origin honours keys, read at each decision:
 * that loop also sees a lost answer, which this middleware never does. Any
 * other such POST (a raw call to no mapped operation) is sent once.
 */
function getRetryConfigForRequest(method: string, url: string, params?: unknown): RetryConfig {
  const continued = (params as { [CONTINUED_OPERATION]?: string } | undefined)?.[CONTINUED_OPERATION];
  const operationName = continued
    ?? PATH_TO_OPERATION[`${method.toUpperCase()}:${normalizeUrlPath(url)}`];

  const config = retryConfigFor(operationName);
  if (method.toUpperCase() === "POST" && !isIdempotent(method, operationName ?? "")) {
    return { ...config, maxAttempts: 1 };
  }
  return config;
}

type FailureReporter = (options: { request: Request; error: unknown }) => void;

/** The caller's `Idempotency-Key` among a call's headers, matched case-insensitively. */
function callerIdempotencyKey(options: RequestOptions | undefined): string | undefined {
  const headers = options?.headers;
  if (!headers) return undefined;
  for (const [name, value] of Object.entries(headers)) {
    if (name.toLowerCase() === "idempotency-key") return value;
  }
  return undefined;
}

/**
 * A keyed create's lost answer (basecamp-sdk SPEC §13 "The key on an
 * ambiguous failure"): `network`, carrying the key it sent and the failure as
 * its cause, and not retryable, since a blind resend duplicates the create on
 * a server that does not honour keys.
 */
function keyedTransportError(error: unknown, key: string): FizzyError {
  const cause = error instanceof Error ? error : undefined;
  return new FizzyError("network", `Network error: ${cause?.message ?? String(error)}`, {
    retryable: false,
    hint: "The create may or may not have happened: check, or resend it under the same Idempotency-Key",
    cause,
    idempotencyKey: key,
  });
}

/**
 * Fails a read under the require freshness mode that maps to success but is
 * not confirmed fresh (basecamp-sdk SPEC §13 "Freshness mode"), once every
 * other middleware has seen its answer.
 */
function createFreshnessMiddleware(baseUrl: string): Middleware {
  return {
    onResponse({ request, response }) {
      requireFresh(request.method, requestOptionsFor(request), response, baseUrl);
      return undefined;
    },
  };
}

/** The owned headers that describe the request rather than carry credentials. */
const DESCRIPTIVE_HEADERS = ["Accept", "User-Agent", "Content-Type"] as const;

/**
 * Internal (not re-exported from the package index): exported for the tests,
 * which pass their own `bodyCache` to see what the middleware still holds.
 */
export function createRetryMiddleware(
  sendApplied: (request: Request, requestOptions: RequestOptions | undefined) => Promise<Response>,
  hooks?: FizzyHooks,
  authStrategy?: AuthStrategy,
  onFailure?: FailureReporter,
  credentialNames?: Set<string>,
  bodyCache: Map<string, ArrayBuffer | null> = new Map(),
): Middleware {
  // Each write's buffer is keyed by a value no other call on this client can
  // share: two writes to one URL in the same millisecond would otherwise
  // share method, URL and time, and one's cleanup (or buffer) would land on
  // the other's, resending it without its body. The key rides on the
  // request's header so it survives a later middleware rebuilding the request.
  let sequence = 0;

  return {
    async onRequest({ request }) {
      const method = request.method.toUpperCase();
      if (method === "POST" || method === "PUT" || method === "PATCH") {
        const requestId = `${method}:${request.url}:${Date.now()}:${++sequence}`;
        request.headers.set("X-Request-Id", requestId);

        if (request.body) {
          const cloned = request.clone();
          bodyCache.set(requestId, await cloned.arrayBuffer());
        } else {
          bodyCache.set(requestId, null);
        }
      }

      return request;
    },

    async onResponse({ request, response, params }) {
      const retryConfig = getRetryConfigForRequest(request.method, request.url, params);
      const requestId = request.headers.get("X-Request-Id");
      const cleanupBody = () => { if (requestId) bodyCache.delete(requestId); };

      let currentResponse = response;
      let attempt = parseInt(request.headers.get("X-Retry-Attempt") || "0", 10);
      if (Number.isNaN(attempt)) attempt = 0;

      try {
        // An only-if-cached 504 is a cache miss, final: a resend finds the
        // same empty cache, so it is never retried.
        while (retryConfig.retryOn.includes(currentResponse.status) &&
               !isOnlyIfCachedMiss(currentResponse) &&
               attempt < retryConfig.maxAttempts - 1) {
          // Retry-After for 429, backoff otherwise
          const delay = retryDelay(currentResponse, retryConfig, attempt);

          // Fire hook
          if (hooks?.onRetry) {
            const info: RequestInfo = {
              method: request.method,
              url: request.url,
              attempt: attempt + 1,
            };
            try {
              hooks.onRetry(info, attempt + 1,
                new Error(`HTTP ${currentResponse.status}: ${currentResponse.statusText || "Request failed"}`), delay);
            } catch { /* hooks must not interrupt */ }
          }

          // The call's cancellation also cancels the backoff.
          await sleepUnlessAborted(delay, request.signal);
          attempt++;

          // Build retry request
          let body: ArrayBuffer | null = null;
          if (requestId && bodyCache.has(requestId)) {
            body = bodyCache.get(requestId) ?? null;
          }
          const retryHeaders = new Headers(request.headers);
          retryHeaders.set("X-Retry-Attempt", String(attempt));

          if (authStrategy) {
            await authenticate(authStrategy, retryHeaders, credentialNames);
            // The re-authentication refreshes the credentials only: the
            // SDK's Accept, User-Agent and Content-Type go back on as the
            // first attempt sent them.
            for (const name of DESCRIPTIVE_HEADERS) {
              const value = request.headers.get(name);
              if (value === null) retryHeaders.delete(name);
              else retryHeaders.set(name, value);
            }
          }

          // Rebuilt from the request the middleware built (the SDK's own
          // headers), then the call's options applied again, as on attempt 1.
          const retryRequest = new Request(request.url, {
            method: request.method,
            headers: retryHeaders,
            body,
            signal: request.signal,
          });
          // The store's validator stays recognisable as the store's, so the
          // store can replace or withdraw it for this attempt.
          if (hasStoreValidator(request)) markStoreValidator(retryRequest);
          // A raw call's caller headers stay the caller's on every attempt.
          if (rawCallerHeaders.has(request)) rawCallerHeaders.add(retryRequest);
          // The same call to an observe pass's tally, which counts the
          // answer each GET finally got.
          continuesCall(retryRequest, request);
          currentResponse = await sendApplied(retryRequest, requestOptionsFor(request));
        }

        return currentResponse;
      } catch (error) {
        await onFailure?.({ request, error });
        throw error;
      } finally {
        cleanupBody();
      }
    },

    // A write whose first send throws (a redirect of a write, refused)
    // never reaches onResponse, so its buffered body is dropped here. Returns
    // nothing, so the error goes on as it was.
    onError({ request }) {
      const requestId = request.headers.get("X-Request-Id");
      if (requestId) bodyCache.delete(requestId);
    },
  };
}

// =============================================================================
// Pagination Helpers
// =============================================================================

/**
 * The origin a hand-driven walk may follow next links on and send
 * `authHeader` to: `trustedOrigin`'s when given, else the first response's.
 * A first response that a redirect answered can't vouch for its own origin
 * (fetch follows redirects, so it may be foreign, and the original request's
 * URL is not on the Response), so without `trustedOrigin` such a walk is
 * refused before it follows anything.
 */
function walkOrigin(initialResponse: Response, trustedOrigin: string | undefined): string {
  if (trustedOrigin !== undefined) return trustedOrigin;
  if (initialResponse.redirected) {
    throw new FizzyError(
      "usage",
      "Cannot follow pagination from a redirected response without a trusted origin",
      { hint: "Pass the client's base URL as trustedOrigin." },
    );
  }
  return initialResponse.url;
}

/**
 * Fetches all pages of a paginated resource using Link header pagination.
 *
 * Next links are followed, with `authHeader`, only on `trustedOrigin`'s
 * origin (the client's base URL, say). Without it the first response's
 * origin is trusted, unless a redirect answered it: then the walk is refused
 * with a `usage` FizzyError when there is a next page to follow.
 */
export async function fetchAllPages<T>(
  initialResponse: Response,
  parse: (response: Response) => Promise<T[]>,
  authHeader?: string,
  trustedOrigin?: string,
): Promise<T[]> {
  const results: T[] = [];
  for await (const items of paginateAll(initialResponse, parse, authHeader, trustedOrigin)) {
    results.push(...items);
  }
  return results;
}

/**
 * Async generator that yields pages of results one at a time.
 *
 * Follows next links as {@link fetchAllPages} does, under the same origin rule.
 */
export async function* paginateAll<T>(
  initialResponse: Response,
  parse: (response: Response) => Promise<T[]>,
  authHeader?: string,
  trustedOrigin?: string,
): AsyncGenerator<T[], void, unknown> {
  let response = initialResponse;

  while (true) {
    const items = await parse(response.clone());
    yield items;

    // The origin is settled only once there is a next link to follow.
    if (!parseNextLink(response.headers.get("Link"))) break;
    const origin = walkOrigin(initialResponse, trustedOrigin);
    const link = resolveNextLink(response.headers.get("Link"), response.url, origin);
    if (!link) break;

    if (!link.sameOrigin) {
      throw new Error(`Pagination Link header points to different origin: ${link.url}`);
    }
    const nextUrl = link.url;

    const headers = new Headers({ Accept: "application/json" });
    if (authHeader) {
      // A caller's authHeader that Headers refuses is refused without its value.
      assertSendable("Authorization", authHeader);
      headers.set("Authorization", authHeader);
    }

    response = await fetchOnOrigin(new URL(origin).origin, new Request(nextUrl, { headers }));
  }
}

// Re-export pagination utilities
export { parseNextLink, resolveURL, isSameOrigin };

// =============================================================================
// Service Registration
// =============================================================================

function registerServices(
  defineService: <T>(name: string, factory: () => T) => void,
  client: RawClient,
  fetchPage: (url: string) => Promise<Response>,
  baseUrl: string,
  hooks?: FizzyHooks,
) {
  defineService("boards", () => new BoardsService(client, hooks, fetchPage, baseUrl));
  defineService("cards", () => new CardsService(client, hooks, fetchPage, baseUrl));
  defineService("columns", () => new ColumnsService(client, hooks, fetchPage, baseUrl));
  defineService("comments", () => new CommentsService(client, hooks, fetchPage, baseUrl));
  defineService("devices", () => new DevicesService(client, hooks, fetchPage, baseUrl));
  defineService("identity", () => new IdentityService(client, hooks, fetchPage, baseUrl));
  defineService("notifications", () => new NotificationsService(client, hooks, fetchPage, baseUrl));
  defineService("pins", () => new PinsService(client, hooks, fetchPage, baseUrl));
  defineService("reactions", () => new ReactionsService(client, hooks, fetchPage, baseUrl));
  defineService("sessions", () => new SessionsService(client, hooks, fetchPage, baseUrl));
  defineService("steps", () => new StepsService(client, hooks, fetchPage, baseUrl));
  defineService("tags", () => new TagsService(client, hooks, fetchPage, baseUrl));
  defineService("uploads", () => new UploadsService(client, hooks, fetchPage, baseUrl));
  defineService("users", () => new UsersService(client, hooks, fetchPage, baseUrl));
  defineService("webhooks", () => new WebhooksService(client, hooks, fetchPage, baseUrl));
  defineService("miscellaneous", () => new MiscellaneousService(client, hooks, fetchPage, baseUrl));
}
