import { describe, it, expect, afterAll, afterEach, beforeAll } from "vitest";
import { readdirSync, readFileSync } from "fs";
import { join, basename } from "path";
import { fileURLToPath } from "url";
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";
import {
  CACHE_POLICY,
  createFizzyClient,
  CookieAuth,
  FizzyError,
  FRESHNESS_MODE,
  NotConfirmedError,
  OutcomeUnknownError,
  requestOptionsFor,
  type FizzyClient,
  type Board,
  type CachePolicy,
  type Page,
  type UpdateBoardRequest,
  type RequestOptions,
  UploadsService,
} from "@37signals/fizzy";

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

interface MockResponse {
  status: number;
  headers?: Record<string, string>;
  body?: unknown;
  /** Milliseconds the mock holds its answer (see mockDelay). */
  delay?: number;
  /** The request is logged, then its connection fails: no response reaches the SDK. */
  networkError?: boolean;
}

interface Assertion {
  type: string;
  expected?: unknown;
  path?: string;
  min?: number;
  max?: unknown;
  /** requestPath, requestQueryParam, requestMethod, headerValue, headerPresent, headerInjected and headerAbsent: which recorded request to check (default 0, the first). */
  index?: number;
  /** requestBodyField: the field's JSON value must equal this, when present. */
  value?: unknown;
  /** requestHeaderSame: the second request compared with the one at `index`. */
  otherIndex?: number;
}

interface CaseRequestOptions {
  headers?: Record<string, string>;
  probe?: string;
  cachePolicy?: CachePolicy;
  /** The freshness mode (basecamp-sdk SPEC §13), under the SDK's FRESHNESS_MODE key. */
  freshness?: string;
}

/** A call made before the case's own, on the same client (basecamp-sdk SPEC §19). */
interface PriorCall {
  operation: string;
  method?: string;
  path?: string;
  pathParams?: Record<string, unknown>;
  requestBody?: Record<string, unknown>;
  requestOptions?: CaseRequestOptions;
}

/** What a dispatch fails with: a FizzyError, or a require-mode read's NotConfirmedError. */
type CaseError = FizzyError | NotConfirmedError;

interface TestCase {
  name: string;
  description?: string;
  operation: string;
  method: string;
  path: string;
  pathParams?: Record<string, unknown>;
  requestBody?: Record<string, unknown>;
  queryParams?: Record<string, string | string[]>;
  configOverrides?: {
    baseUrl?: string;
    maxPages?: number;
    maxItems?: number;
    maxRetries?: number;
    auth?: string;
    developmentHttpHosts?: string[];
    /** The storage hop's stall bound, in ms: see the UploadsUpload arm of dispatch. */
    storageStallTimeoutMs?: number;
    /** The SDK's own response store: `enableCache` here. */
    cacheEnabled?: boolean;
  };
  mockResponses: MockResponse[];
  assertions: Assertion[];
  tags?: string[];
  /** Page reads: a literal continuation for the first call; {origin} stands for the mock server's origin. */
  continuation?: string;
  /**
   * Page reads: how many more times to call after the first, each with the
   * previous page's `next` passed through its string form. Stops early when a
   * page has no next. Assertions read the last page.
   */
  followNext?: number;
  /**
   * Per-call request options for this case's call: headers become caller
   * headers, probe travels as an opaque value under the runner's PROBE key,
   * cachePolicy under the SDK's own CACHE_POLICY key, and freshness under
   * its FRESHNESS_MODE key.
   */
  requestOptions?: CaseRequestOptions;
  /**
   * Calls made first, in order, on the same client, each answered from the
   * front of mockResponses. Not asserted; one that fails fails the case as a
   * fixture error.
   */
  priorCalls?: PriorCall[];
}

// ---------------------------------------------------------------------------
// Request options probe
// ---------------------------------------------------------------------------

/**
 * The runner's own request-options value key. The fixture's
 * `requestOptions.probe` travels under it, opaque to the SDK; the probe
 * transport below, standing in for an app's `fetch`, reads it back with
 * `requestOptionsFor` and reflects it into X-Conformance-Probe, the only way
 * the value can reach the wire.
 */
const PROBE = Symbol("conformance-probe");

/**
 * Cases whose dispatch arm forwarded their request options. A case carrying
 * requestOptions on an arm that drops them would run without them, and could
 * pass for the wrong reason, so such a case fails.
 */
const forwardedOptions = new WeakSet<TestCase>();

function requestOptionsOf(tc: TestCase): RequestOptions | undefined {
  const ro = tc.requestOptions;
  if (!ro) return undefined;
  forwardedOptions.add(tc);
  const values = {
    ...(ro.probe !== undefined ? { [PROBE]: ro.probe } : {}),
    ...(ro.cachePolicy !== undefined ? { [CACHE_POLICY]: ro.cachePolicy } : {}),
    ...(ro.freshness !== undefined ? { [FRESHNESS_MODE]: ro.freshness } : {}),
  };
  return {
    ...(ro.headers ? { headers: ro.headers } : {}),
    ...(Reflect.ownKeys(values).length > 0 ? { values } : {}),
  };
}

/**
 * A prior call as a case of its own, so it dispatches through the same arms
 * and its request options are held to the same forwarding check. It keeps the
 * case's client configuration, and nothing it carries is asserted.
 */
function priorCase(tc: TestCase, prior: PriorCall, position: number): TestCase {
  return {
    name: `${tc.name} (prior call ${position + 1}, ${prior.operation})`,
    operation: prior.operation,
    method: prior.method ?? "",
    path: prior.path ?? "",
    ...(prior.pathParams !== undefined ? { pathParams: prior.pathParams } : {}),
    ...(prior.requestBody !== undefined ? { requestBody: prior.requestBody } : {}),
    ...(prior.requestOptions !== undefined ? { requestOptions: prior.requestOptions } : {}),
    ...(tc.configOverrides !== undefined ? { configOverrides: tc.configOverrides } : {}),
    mockResponses: [],
    assertions: [],
  };
}

/**
 * The case's test timeout: the runner's default, plus every mock delay it
 * holds the SDK for (read_your_writes' expiry case waits out the 15 s TTL).
 */
function caseTimeoutMs(tc: TestCase): number {
  return 30_000 + tc.mockResponses.reduce((total, mock) => total + (mock.delay ?? 0), 0);
}

async function probeTransport(request: Request): Promise<Response> {
  const probe = requestOptionsFor(request)?.values?.[PROBE];
  if (typeof probe === "string") request.headers.set("X-Conformance-Probe", probe);
  // Resolved per request so MSW's interception of globalThis.fetch applies.
  return globalThis.fetch(request);
}

// ---------------------------------------------------------------------------
// Request log
// ---------------------------------------------------------------------------

interface RequestLog {
  count: number;
  times: number[];
  lastRequest: Request | null;
  bodies: (Record<string, unknown> | null)[];
  /** Each request's body as sent, "" when it had none. */
  rawBodies: string[];
  paths: string[];
  /** Every request's method, in order, for requestMethod. */
  methods: string[];
  /** Every request's full URL, in order. */
  urls: string[];
  /** Every request's headers (names lower-cased), in order, for headerInjected. */
  headers: Record<string, string>[];
}

function freshLog(): RequestLog {
  return { count: 0, times: [], lastRequest: null, bodies: [], rawBodies: [], paths: [], methods: [], urls: [], headers: [] };
}

/** The mock server's origin: the configured base URL's, which `{origin}` in a case stands for. */
function mockOrigin(tc: TestCase | undefined): string {
  return new URL(tc?.configOverrides?.baseUrl ?? "http://localhost:9876").origin;
}

// ---------------------------------------------------------------------------
// Foreign origin
// ---------------------------------------------------------------------------

/**
 * The runner's second mock origin. MSW serves it with a handler of its own, so a
 * request the SDK sends there is answered (from the same mockResponses queue) and
 * logged apart from the API origin's, for foreignRequestCount.
 */
const FOREIGN_ORIGIN = "http://foreign.localhost:9877";
const FOREIGN_ORIGIN_TOKEN = "{{foreignOrigin}}";

/**
 * Replaces {{foreignOrigin}} anywhere in a mock response header value. Any other
 * "{{" left behind is a fixture error, thrown rather than served: a typo'd token
 * served literally reads as a same-origin path, and a case counting foreign
 * requests would then pass having never named the foreign origin.
 */
function resolveHeaders(headers: Record<string, string> | undefined): Record<string, string> {
  const resolved: Record<string, string> = {};
  for (const [name, value] of Object.entries(headers ?? {})) {
    const replaced = value.split(FOREIGN_ORIGIN_TOKEN).join(FOREIGN_ORIGIN);
    if (replaced.includes("{{")) {
      throw new Error(`Fixture error: unrecognised header token in ${name}: ${JSON.stringify(value)} (only {{foreignOrigin}} is defined)`);
    }
    resolved[name] = replaced;
  }
  return resolved;
}

/**
 * The origin the Go and Rust runners configure when a case sets no
 * configOverrides.baseUrl, so the one a fixture writes a same-origin absolute
 * Link in (read_your_writes.json's walk).
 */
const FIXTURE_DEFAULT_ORIGIN = "https://fizzy.do";

/**
 * In a case with no configOverrides.baseUrl, each Link target on exactly
 * FIXTURE_DEFAULT_ORIGIN moves to the mock's origin, path and query kept, as
 * the Go, Rust and Ruby runners serve it. Any other target (another scheme,
 * host or port, a relative one) is left as written, so a cross-origin Link
 * stays one.
 */
function rewriteDefaultOriginLink(headers: Record<string, string>, tc: TestCase): Record<string, string> {
  const link = headers.Link;
  if (link === undefined || tc.configOverrides?.baseUrl !== undefined) return headers;
  const rewritten = link.replace(/<([^>]*)>/g, (whole, target: string) => {
    let url: URL;
    try {
      url = new URL(target);
    } catch {
      return whole;
    }
    if (url.origin !== FIXTURE_DEFAULT_ORIGIN || url.username || url.password) return whole;
    return `<${mockOrigin(tc)}${url.pathname}${url.search}${url.hash}>`;
  });
  return { ...headers, Link: rewritten };
}

/**
 * Whether a list case means a walk: it asserts urlOrigin, or it has more than
 * one mock and one carries a Link (the Ruby runner's should_paginate?). Any
 * other list case reads the first page alone.
 */
function shouldWalk(tc: TestCase): boolean {
  if (tc.assertions.some((a) => a.type === "urlOrigin")) return true;
  return tc.mockResponses.length > 1 && tc.mockResponses.some((m) => m.headers?.Link !== undefined);
}

/**
 * Replaces {{origin}} (the mock server's origin, the client's configured base
 * URL's) and {{foreignOrigin}} in every string of a mock response body, at any
 * depth. Any other "{{" left behind is a fixture error, as in headers.
 */
function resolveBody(body: unknown, origin: string): unknown {
  if (typeof body === "string") {
    const replaced = body.split("{{origin}}").join(origin).split(FOREIGN_ORIGIN_TOKEN).join(FOREIGN_ORIGIN);
    if (replaced.includes("{{")) {
      throw new Error(`Fixture error: unrecognised body token in ${JSON.stringify(body)} (only {{origin}} and {{foreignOrigin}} are defined)`);
    }
    return replaced;
  }
  if (Array.isArray(body)) return body.map((item) => resolveBody(item, origin));
  if (typeof body === "object" && body !== null) {
    return Object.fromEntries(Object.entries(body).map(([key, value]) => [key, resolveBody(value, origin)]));
  }
  return body;
}

/** Everything an error renders to a caller, a log or a hook: message, hint, String(), JSON, stack, cause chain. */
function errorRenderings(error: unknown): string {
  const parts: string[] = [];
  let at: unknown = error;
  for (let depth = 0; at !== undefined && at !== null && depth < 8; depth++) {
    parts.push(String(at));
    if (at instanceof Error) parts.push(at.message, at.stack ?? "");
    if (at instanceof FizzyError) parts.push(at.hint ?? "", at.body ?? "");
    try {
      parts.push(JSON.stringify(at));
    } catch {
      // A circular value renders no JSON.
    }
    at = (at as { cause?: unknown }).cause;
  }
  return parts.join("\n");
}

// ---------------------------------------------------------------------------
// Retry-enabled test suites
// ---------------------------------------------------------------------------

// request_options.json pins that options reach every retry attempt, so the
// SDK must retry there; cache_policy.json pins that the policy's directive
// does, and that a cache-only 504 is not retried.
// uploads.json pins that the storage PUT is resent on 503 under the client's
// retry settings, so the client must have them on.
// idempotency_key.json pins that a create on an honoured origin is retried, one
// on an origin not known to honour keys is attempted once, and when the probe
// goes out, which only means something with retry on.
const RETRY_ENABLED_FILES = new Set(["retry.json", "idempotency.json", "error-mapping.json", "status-codes.json", "request_options.json", "executor.json", "cache_policy.json", "uploads.json", "idempotency_key.json"]);

/**
 * A case carrying configOverrides.maxRetries decides for itself and wins over
 * the per-file rule. TypeScript exposes no numeric cap — its retry middleware
 * is driven by the per-operation retry.max ceiling — so the cap maps onto the
 * on/off knob that is its spelling of the same contract.
 *
 * The cutoff is `> 1`, not `> 0`, because the key is a TOTAL attempt count: 0
 * and 1 both mean exactly one attempt, and one attempt is what
 * enableRetry: false spells here. Mapping 1 to enabled would hand this runner
 * the per-operation ceiling of 3 attempts while the numeric SDKs made exactly
 * one. A cap above 1 only re-asserts the default policy here.
 */
function shouldEnableRetry(tc: TestCase, filename: string): boolean {
  const cap = tc.configOverrides?.maxRetries;
  if (cap != null) {
    return cap > 1;
  }
  return RETRY_ENABLED_FILES.has(filename);
}

/** One path segment, percent-encoded as every Fizzy SDK escapes it. */
function encodePathSegment(value: string): string {
  return encodeURIComponent(value).replace(/[!'()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
}

// ---------------------------------------------------------------------------
// Test file loading
// ---------------------------------------------------------------------------

const __dirname = fileURLToPath(new URL(".", import.meta.url));
const testsDir = join(__dirname, "../../tests");
const testFiles = readdirSync(testsDir)
  .filter((f) => f.endsWith(".json"))
  .sort();

// ---------------------------------------------------------------------------
// MSW server
// ---------------------------------------------------------------------------

const server = setupServer();
beforeAll(() => server.listen({ onUnhandledRequest: "bypass" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

/** The ends of mock delays still pending; each case's are ended after it, so none outlives it. */
const pendingDelays = new Set<() => void>();
afterEach(() => {
  for (const end of [...pendingDelays]) end();
});

/**
 * A mock's `delay`: the answer is held for `ms`, or until the request is
 * aborted (the SDK gave up on it: a caller's signal, or the storage hop's
 * stall bound), whichever comes first, so an abandoned answer never leaks
 * into the next case or holds up teardown. MSW rejects the aborted fetch
 * itself; the handler's answer then goes nowhere.
 */
function mockDelay(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise((resolve) => {
    const end = () => {
      clearTimeout(timer);
      signal.removeEventListener("abort", end);
      pendingDelays.delete(end);
      resolve();
    };
    const timer = setTimeout(end, ms);
    pendingDelays.add(end);
    if (signal.aborted) end();
    else signal.addEventListener("abort", end, { once: true });
  });
}

// ---------------------------------------------------------------------------
// Operation dispatcher
// ---------------------------------------------------------------------------

function stringArray(value: unknown): string[] | undefined {
  if (Array.isArray(value)) return value.map(String);
  if (value === undefined || value === null || value === "") return undefined;
  return [String(value)];
}

/**
 * Drives a page-read case: the first call takes the case's literal
 * `continuation` (if any), then `followNext` more calls each take the previous
 * page's `next`, through its string form — a JSON round trip, as a caller
 * persisting it would. Stops early on a page with no next. Returns the last.
 */
async function readPageChain(
  tc: TestCase,
  read: (continuation: string | undefined) => Promise<Page<unknown>>,
): Promise<Page<unknown>> {
  // A case's literal continuation names the mock server as {origin}.
  let page = await read(tc.continuation?.replaceAll("{origin}", mockOrigin(tc)));
  for (let i = 0; i < (tc.followNext ?? 0); i++) {
    if (page.next === null) break;
    const stored = JSON.parse(JSON.stringify(page.next)) as string;
    page = await read(stored);
  }
  return page;
}

/** The responseMeta keys a page-read case asserts, read off its last Page. */
function pageMeta(page: Page<unknown>): Record<string, unknown> {
  return {
    itemCount: page.items.length,
    hasNext: page.hasNext,
    next: page.next,
    totalCount: page.totalCount,
  };
}

async function dispatch(
  client: FizzyClient,
  tc: TestCase,
): Promise<{ data?: unknown; response?: Response; error?: CaseError }> {
  const p = tc.pathParams ?? {};
  const body = tc.requestBody ?? {};

  try {
    let data: unknown;

    switch (tc.operation) {
      // Boards
      case "ListBoards":
        // A list walks only where the case means a walk (shouldWalk); any
        // other case reads the first page, as the Ruby runner's list does.
        data = shouldWalk(tc)
          ? await client.boards.list(undefined, requestOptionsOf(tc))
          : (await client.boards.listPage(undefined, requestOptionsOf(tc))).items;
        break;
      case "ListBoardsPage":
        data = pageMeta(await readPageChain(tc, (continuation) =>
          client.boards.listPage(continuation === undefined ? undefined : { continuation }, requestOptionsOf(tc))));
        break;
      case "ListColumnCardsPage":
        data = pageMeta(await readPageChain(tc, (continuation) =>
          client.cards.listColumnCardsPage(
            String(p.boardId),
            String(p.columnId),
            continuation === undefined ? undefined : { continuation },
          )));
        break;
      case "SearchCardsPage": {
        const q = tc.queryParams?.q;
        data = pageMeta(await readPageChain(tc, (continuation) => {
          const options: { q?: string; continuation?: string } = {};
          if (q !== undefined) options.q = String(q);
          if (continuation !== undefined) options.continuation = continuation;
          return client.cards.searchCardsPage(options);
        }));
        break;
      }
      case "CreateBoard":
        data = await (client as any).boards.create({
          name: body.name,
          allAccess: body.all_access,
          autoPostponePeriodInDays: body.auto_postpone_period_in_days,
          publicDescription: body.public_description,
        }, requestOptionsOf(tc));
        break;
      case "GetBoard":
        data = await (client as any).boards.get(p.boardId as number, requestOptionsOf(tc));
        break;
      case "ListBoardAccesses": {
        const qb = tc.queryParams ?? {};
        data = await (client as any).boards.listBoardAccesses(String(p.boardId), {
          page: qb.page ? Number(qb.page) : undefined,
        });
        break;
      }
      case "UpdateBoard": {
        // Through the typed method, whose result is optional: a board on a
        // 200, undefined on the 204 Fizzy answers when the update removes the
        // caller's own access. Every fixture key maps onto the typed request;
        // one this arm does not know would be dropped, so it fails instead.
        const known = ["name", "all_access", "auto_postpone_period_in_days", "public_description", "user_ids"];
        const unknownKeys = Object.keys(body).filter((key) => !known.includes(key));
        if (unknownKeys.length > 0) {
          throw new Error(`Fixture error: UpdateBoard dispatch does not map requestBody ${unknownKeys.join(", ")}`);
        }
        const request: UpdateBoardRequest = {
          name: body.name as string | undefined,
          allAccess: body.all_access as boolean | undefined,
          autoPostponePeriodInDays: body.auto_postpone_period_in_days as UpdateBoardRequest["autoPostponePeriodInDays"],
          publicDescription: body.public_description as string | undefined,
          userIds: body.user_ids as string[] | undefined,
        };
        const updated: Board | undefined = await client.boards.update(String(p.boardId), request, requestOptionsOf(tc));
        data = updated;
        break;
      }
      case "DeleteBoard":
        data = await (client as any).boards.delete(p.boardId as number, requestOptionsOf(tc));
        break;
      case "PublishBoard":
        data = await (client as any).boards.publishBoard(p.boardId as number);
        break;
      case "UnpublishBoard":
        data = await (client as any).boards.unpublishBoard(p.boardId as number);
        break;

      // Cards
      case "ListCards": {
        const qc = tc.queryParams ?? {};
        data = await (client as any).cards.list({
          boardIds: stringArray(qc["board_ids[]"]),
          tagIds: stringArray(qc["tag_ids[]"]),
          assigneeIds: stringArray(qc["assignee_ids[]"]),
          creatorIds: stringArray(qc["creator_ids[]"]),
          closerIds: stringArray(qc["closer_ids[]"]),
          cardIds: stringArray(qc["card_ids[]"]),
          columnIds: stringArray(qc["column_ids[]"]),
          indexedBy: qc.indexed_by as string | undefined,
          sortedBy: qc.sorted_by as string | undefined,
          assignmentStatus: qc.assignment_status as string | undefined,
          creation: qc.creation as string | undefined,
          closure: qc.closure as string | undefined,
          terms: stringArray(qc["terms[]"]),
        });
        break;
      }
      case "CreateCard":
        data = await (client as any).cards.create({
          title: body.title,
          boardId: body.board_id,
          description: body.description,
          image: body.image,
          createdAt: body.created_at,
          lastActiveAt: body.last_active_at,
        }, requestOptionsOf(tc));
        break;
      case "GetCard":
        data = await (client as any).cards.get(p.cardNumber as number);
        break;
      case "UpdateCard":
        data = await (client as any).cards.update(p.cardNumber as number, body);
        break;
      case "DeleteCard":
        data = await (client as any).cards.delete(p.cardNumber as number);
        break;
      case "AssignCard":
        data = await (client as any).cards.assign(p.cardNumber as number, { assigneeId: body.assignee_id });
        break;
      case "MoveCard":
        data = await (client as any).cards.move(p.cardNumber as number, { boardId: body.board_id as number });
        break;
      case "TriageCard":
        data = await (client as any).cards.triage(p.cardNumber as number, { columnId: body.column_id });
        break;
      case "UnTriageCard":
        data = await (client as any).cards.untriage(p.cardNumber as number);
        break;
      case "PostponeCard":
        data = await (client as any).cards.postpone(p.cardNumber as number);
        break;
      case "UnpinCard":
        data = await (client as any).cards.unpin(p.cardNumber as number);
        break;
      case "CloseCard":
        data = await (client as any).cards.close(p.cardNumber as number, requestOptionsOf(tc));
        break;
      case "ReopenCard":
        data = await (client as any).cards.reopen(p.cardNumber as number);
        break;
      case "TagCard":
        data = await (client as any).cards.tag(p.cardNumber as number, { tagTitle: body.tag_title });
        break;
      case "ListStreamCards":
        data = await (client as any).cards.listStreamCards(p.boardId as number);
        break;
      case "ListPostponedCards":
        data = await (client as any).cards.listPostponedCards(p.boardId as number);
        break;
      case "ListClosedCards":
        data = await (client as any).cards.listClosedCards(p.boardId as number);
        break;
      case "PublishCard":
        data = await (client as any).cards.publishCard(p.cardNumber as number);
        break;
      case "SearchCards": {
        const qs = tc.queryParams ?? {};
        data = await (client as any).cards.searchCards({ q: qs.q });
        break;
      }
      case "ListActivities": {
        const qa = tc.queryParams ?? {};
        data = await (client as any).cards.listActivities({
          creatorIds: stringArray(qa["creator_ids[]"]),
          boardIds: stringArray(qa["board_ids[]"]),
        });
        break;
      }
      case "ListColumnCards":
        data = await (client as any).cards.listColumnCards(p.boardId as number, p.columnId as number);
        break;

      // Comments
      case "ListComments":
        data = await (client as any).comments.list(p.cardNumber as number);
        break;
      case "CreateComment":
        data = await (client as any).comments.create(p.cardNumber as number, body);
        break;
      case "GetComment":
        data = await (client as any).comments.get(p.cardNumber as number, p.commentId as number);
        break;
      case "UpdateComment":
        data = await (client as any).comments.update(p.cardNumber as number, p.commentId as number, body);
        break;
      case "DeleteComment":
        data = await (client as any).comments.delete(p.cardNumber as number, p.commentId as number);
        break;

      // Reactions
      case "ListCardReactions":
        data = await (client as any).reactions.listForCard(p.cardNumber as number);
        break;
      case "CreateCardReaction":
        data = await (client as any).reactions.createForCard(p.cardNumber as number, { content: body.content });
        break;
      case "DeleteCardReaction":
        data = await (client as any).reactions.deleteForCard(p.cardNumber as number, p.reactionId as number);
        break;
      case "ListCommentReactions":
        data = await (client as any).reactions.listForComment(p.cardNumber as number, p.commentId as number);
        break;
      case "CreateCommentReaction":
        data = await (client as any).reactions.createForComment(p.cardNumber as number, p.commentId as number, { content: body.content });
        break;
      case "DeleteCommentReaction":
        data = await (client as any).reactions.deleteForComment(p.cardNumber as number, p.commentId as number, p.reactionId as number);
        break;

      // Steps
      case "ListSteps":
        data = await (client as any).steps.list(p.cardNumber as number);
        break;
      case "CreateStep":
        data = await (client as any).steps.create(p.cardNumber as number, { content: body.content, completed: body.completed });
        break;
      case "GetStep":
        data = await (client as any).steps.get(p.cardNumber as number, p.stepId as number);
        break;
      case "UpdateStep":
        data = await (client as any).steps.update(p.cardNumber as number, p.stepId as number, body);
        break;
      case "DeleteStep":
        data = await (client as any).steps.delete(p.cardNumber as number, p.stepId as number);
        break;

      // Columns
      case "ListColumns":
        data = await (client as any).columns.list(p.boardId as number);
        break;
      case "CreateColumn":
        data = await (client as any).columns.create(p.boardId as number, body);
        break;
      case "GetColumn":
        data = await (client as any).columns.get(p.boardId as number, p.columnId as number);
        break;
      case "UpdateColumn":
        data = await (client as any).columns.update(p.boardId as number, p.columnId as number, body);
        break;
      case "DeleteColumn":
        data = await (client as any).columns.delete(p.boardId as number, p.columnId as number);
        break;

      // Webhooks
      case "ListWebhooks":
        data = await (client as any).webhooks.list(p.boardId as number);
        break;
      case "CreateWebhook":
        data = await (client as any).webhooks.create(p.boardId as number, {
          name: body.name,
          url: body.url,
          subscribedActions: body.subscribed_actions,
        });
        break;
      case "GetWebhook":
        data = await (client as any).webhooks.get(p.boardId as number, p.webhookId as number);
        break;
      case "UpdateWebhook":
        data = await (client as any).webhooks.update(p.boardId as number, p.webhookId as number, {
          name: body.name,
          subscribedActions: body.subscribed_actions,
        });
        break;
      case "DeleteWebhook":
        data = await (client as any).webhooks.delete(p.boardId as number, p.webhookId as number);
        break;
      case "ActivateWebhook":
        data = await (client as any).webhooks.activate(p.boardId as number, p.webhookId as number);
        break;
      case "ListWebhookDeliveries":
        data = await (client as any).webhooks.listWebhookDeliveries(String(p.boardId), String(p.webhookId));
        break;

      // Sessions
      case "CreateSession":
        data = await (client as any).sessions.create({ emailAddress: body.email_address });
        break;
      case "DestroySession":
        data = await (client as any).sessions.destroy();
        break;
      case "RedeemMagicLink":
        data = await (client as any).sessions.redeemMagicLink({ code: body.code });
        break;
      case "CompleteSignup":
        data = await (client as any).sessions.completeSignup({ full_name: body.full_name });
        break;
      case "CompleteJoin":
        data = await (client as any).sessions.completeJoin({ name: body.name });
        break;

      // Identity
      case "GetMyIdentity":
        data = await (client as any).identity.me(requestOptionsOf(tc));
        break;
      case "UpdateMyTimezone":
        data = await (client as any).identity.updateTimezone({ timezoneName: body.timezone_name });
        break;

      // Notifications
      case "ListNotifications":
        data = await (client as any).notifications.list();
        break;
      case "GetNotificationTray": {
        const qt = tc.queryParams ?? {};
        data = await (client as any).notifications.tray({
          includeRead: qt.include_read === "true" ? true : qt.include_read === "false" ? false : undefined,
        });
        break;
      }
      case "BulkReadNotifications":
        data = await (client as any).notifications.bulkRead({ notificationIds: body.notification_ids as number[] });
        break;
      case "ReadNotification":
        data = await (client as any).notifications.read(p.notificationId as number);
        break;
      case "UnreadNotification":
        data = await (client as any).notifications.unread(p.notificationId as number);
        break;

      // Users
      case "ListUsers":
        data = await (client as any).users.list();
        break;
      case "GetUser":
        data = await (client as any).users.get(String(p.userId));
        break;
      case "UpdateUser":
        data = await (client as any).users.update(String(p.userId), body);
        break;
      case "DeactivateUser":
        data = await (client as any).users.deactivate(String(p.userId));
        break;
      case "RequestEmailAddressChange":
        data = await (client as any).users.requestEmailAddressChange(String(p.userId), { emailAddress: body.email_address });
        break;
      case "ConfirmEmailAddressChange":
        data = await (client as any).users.confirmEmailAddressChange(String(p.userId), String(p.emailAddressToken));
        break;
      case "CreateUserDataExport":
        data = await (client as any).users.createUserDataExport(String(p.userId));
        break;
      case "GetUserDataExport":
        data = await (client as any).users.userDataExport(String(p.userId), String(p.exportId));
        break;

      // Pins
      case "ListPins":
        data = await (client as any).pins.list();
        break;

      // Devices
      case "RegisterDevice":
        data = await (client as any).devices.register({ token: body.token as string, platform: body.platform as string });
        break;
      case "UnregisterDevice":
        data = await (client as any).devices.unregister(p.deviceToken as string);
        break;

      // Uploads
      case "CreateDirectUpload":
        data = await (client as any).uploads.createDirect({ blob: body.blob });
        break;

      // Miscellaneous — Access Tokens
      case "ListAccessTokens":
        data = await (client as any).miscellaneous.listAccessTokens();
        break;
      case "CreateAccessToken":
        data = await (client as any).miscellaneous.createAccessToken({ description: body.description, permission: body.permission });
        break;
      case "DeleteAccessToken":
        data = await (client as any).miscellaneous.deleteAccessToken(p.accessTokenId as string);
        break;

      // Miscellaneous — Account
      case "UpdateAccountEntropy":
        data = await (client as any).miscellaneous.updateAccountEntropy({ autoPostponePeriodInDays: body.auto_postpone_period_in_days });
        break;
      case "CreateAccountExport":
        data = await (client as any).miscellaneous.createAccountExport();
        break;
      case "GetAccountExport":
        data = await (client as any).miscellaneous.accountExport(p.exportId as string);
        break;
      case "GetJoinCode":
        data = await (client as any).miscellaneous.joinCode();
        break;
      case "UpdateJoinCode":
        data = await (client as any).miscellaneous.updateJoinCode({ usageLimit: body.usage_limit });
        break;
      case "ResetJoinCode":
        data = await (client as any).miscellaneous.resetJoinCode();
        break;
      case "GetAccountSettings":
        data = await (client as any).miscellaneous.accountSettings();
        break;
      case "UpdateAccountSettings":
        data = await (client as any).miscellaneous.updateAccountSettings({ name: body.name });
        break;

      // Miscellaneous — Board extras
      case "UpdateBoardEntropy":
        data = await (client as any).miscellaneous.updateBoardEntropy(p.boardId as number, { autoPostponePeriodInDays: body.auto_postpone_period_in_days });
        break;
      case "UpdateBoardInvolvement":
        data = await (client as any).miscellaneous.updateBoardInvolvement(p.boardId as number, { involvement: body.involvement });
        break;

      // Miscellaneous — Card read/unread
      case "MarkCardRead":
        data = await (client as any).miscellaneous.markCardRead(p.cardNumber as number);
        break;
      case "MarkCardUnread":
        data = await (client as any).miscellaneous.markCardUnread(p.cardNumber as number);
        break;

      // Miscellaneous — Column movement
      case "MoveColumnLeft":
        data = await (client as any).miscellaneous.moveColumnLeft(p.columnId as number);
        break;
      case "MoveColumnRight":
        data = await (client as any).miscellaneous.moveColumnRight(p.columnId as number);
        break;

      // Miscellaneous — Notification settings
      case "GetNotificationSettings":
        data = await (client as any).miscellaneous.notificationSettings();
        break;
      case "UpdateNotificationSettings":
        data = await (client as any).miscellaneous.updateNotificationSettings({ bundleEmailFrequency: body.bundle_email_frequency });
        break;

      // Miscellaneous — User extras
      case "DeleteUserAvatar":
        data = await (client as any).miscellaneous.deleteUserAvatar(p.userId as string);
        break;
      case "CreatePushSubscription":
        data = await (client as any).miscellaneous.createPushSubscription(p.userId as string, { endpoint: body.endpoint, p256dhKey: body.p256dh_key, authKey: body.auth_key });
        break;
      case "DeletePushSubscription":
        data = await (client as any).miscellaneous.deletePushSubscription(p.userId as string, p.pushSubscriptionId as string);
        break;
      case "UpdateUserRole":
        data = await (client as any).miscellaneous.updateUserRole(p.userId as string, { role: body.role });
        break;

      // Uploads — the one-call composite (README "Uploads"): requestBody is its
      // input, and its result is the UploadedFile in the wire's snake_case.
      case "UploadsUpload": {
        // configOverrides.storageStallTimeoutMs shortens the storage hop's
        // stall bound through the SDK's private test seam: UploadsService's
        // storage-hop settings (StorageHopSettings.stallTimeoutMs), passed to
        // a service built over this client's raw client, which carries the
        // client's own storage-hop settings (User-Agent, retry, plain-HTTP
        // policy) beneath it. It is not client configuration: the bound is a
        // constant. Without the override the client's own service is used.
        const stall = tc.configOverrides?.storageStallTimeoutMs;
        const uploads = stall !== undefined
          ? new UploadsService(client.raw, undefined, undefined, undefined, { stallTimeoutMs: stall })
          : client.uploads;
        const file = await uploads.upload(
          new TextEncoder().encode(String(body.data)),
          { filename: body.filename as string, contentType: body.contentType as string | undefined },
          requestOptionsOf(tc),
        );
        data = {
          signed_id: file.signedId,
          attachable_sgid: file.attachableSgid,
          filename: file.filename,
          content_type: file.contentType,
          byte_size: file.byteSize,
        };
        break;
      }

      default:
        throw new Error(`Unknown operation: ${tc.operation}`);
    }

    return { data };
  } catch (err) {
    // A require-mode read that was not confirmed fresh fails with
    // NotConfirmedError, which is not a FizzyError (basecamp-sdk SPEC §13).
    if (err instanceof FizzyError || err instanceof NotConfirmedError) {
      return { error: err };
    }
    throw err;
  }
}

// ---------------------------------------------------------------------------
// Test runner
// ---------------------------------------------------------------------------

for (const file of testFiles) {
  const suiteName = basename(file, ".json");
  const cases: TestCase[] = JSON.parse(
    readFileSync(join(testsDir, file), "utf-8"),
    // Preserve integers beyond MAX_SAFE_INTEGER as strings (Node 22+ reviver with source text)
    function (_key: string, value: unknown) {
      const ctx = arguments[2] as { source?: string } | undefined;
      if (typeof value === "number" && ctx?.source && !Number.isSafeInteger(value) && /^-?\d+$/.test(ctx.source)) {
        return ctx.source;
      }
      return value;
    },
  );
  const filename = basename(file);

  describe(suiteName, () => {
    for (const tc of cases) {
      it(tc.name, async () => {
        const log = freshLog();
        const foreignLog = freshLog();
        let mockIdx = 0;

        // Determine base URL
        const configOverrides = tc.configOverrides ?? {};
        const baseUrl = (configOverrides.baseUrl as string) ?? "http://localhost:9876";

        // Check for HTTPS enforcement test (non-localhost HTTP URL)
        const hasUsageErrorAssertion = tc.assertions.some(
          (a) => a.type === "errorCode" && a.expected === "usage",
        );
        const hasZeroRequestAssertion = tc.assertions.some(
          (a) => a.type === "requestCount" && a.expected === 0,
        );

        // Fixture errors fail the case before anything runs, the client-construction
        // cases below included.
        const mockResponses = tc.mockResponses.map((m) => ({
          ...m,
          headers: rewriteDefaultOriginLink(resolveHeaders(m.headers), tc),
          body: resolveBody(m.body, mockOrigin(tc)),
        }));
        const authMode = configOverrides.auth ?? "bearer";
        if (authMode !== "bearer" && authMode !== "cookie") {
          throw new Error(`Fixture error: unknown configOverrides.auth ${JSON.stringify(authMode)}`);
        }

        // A page-read case with a continuation expects the read, not client
        // creation, to fail: it is dispatched like any other case.
        // A page read refusing a call (a missing required query parameter)
        // is dispatched too.
        // A case carrying request options expects the call to refuse them.
        // A path argument the call refuses (paths.json) is dispatched too: only
        // a case overriding the base URL asks what client creation does.
        if (hasUsageErrorAssertion && hasZeroRequestAssertion && configOverrides.baseUrl !== undefined && tc.continuation === undefined && !tc.operation.endsWith("Page") && tc.requestOptions === undefined) {
          // This test expects client creation to fail
          try {
            createFizzyClient({
              accessToken: "test-token",
              baseUrl,
              enableRetry: false,
              // A development-host refusal case must be refused with the
              // hosts listed, not for want of them.
              developmentHttpHosts: configOverrides.developmentHttpHosts,
            });
            // If client creation didn't throw, try dispatching
            expect.unreachable("Expected FizzyError with code 'usage'");
          } catch (err) {
            expect(err).toBeInstanceOf(FizzyError);
            const fizzyErr = err as FizzyError;
            for (const assertion of tc.assertions) {
              checkAssertion(assertion, log, foreignLog, undefined, fizzyErr, undefined);
            }
          }
          return;
        }

        if (new URL(baseUrl).origin === FOREIGN_ORIGIN) {
          throw new Error(`Fixture error: baseUrl ${baseUrl} is the runner's foreign origin`);
        }

        // One queue, answered by whichever origin is asked next.
        const recordAndRespond = async (request: Request, into: RequestLog, overflow: () => Response) => {
          // The queue slot is taken as the request arrives, before anything
          // is awaited, so a request arriving while an earlier one is still
          // held (a delayed mock) gets the next mock, not the same one.
          const mock = mockIdx < mockResponses.length ? mockResponses[mockIdx++]! : undefined;
          into.count++;
          into.times.push(Date.now());
          into.lastRequest = request.clone();
          into.paths.push(new URL(request.url).pathname);
          into.methods.push(request.method);
          into.urls.push(request.url);
          into.headers.push(Object.fromEntries(request.headers));

          // Parse body
          try {
            const text = await request.clone().text();
            into.rawBodies.push(text);
            if (text) {
              into.bodies.push(JSON.parse(text));
            } else {
              into.bodies.push(null);
            }
          } catch {
            if (into.rawBodies.length < into.bodies.length + 1) into.rawBodies.push("");
            into.bodies.push(null);
          }

          if (mock?.networkError) return HttpResponse.error();
          if (mock) {
            if (mock.delay !== undefined && mock.delay > 0) {
              await mockDelay(mock.delay, request.signal);
              if (request.signal.aborted) return Response.error();
            }
            const headers = new Headers(mock.headers);
            const responseBody =
              mock.body !== null && mock.body !== undefined
                ? JSON.stringify(mock.body)
                : null;
            return new HttpResponse(responseBody, {
              status: mock.status,
              headers,
            });
          }
          return overflow();
        };

        // Overflow: for pagination tests return empty array, otherwise 500
        const pageOverflow = () => {
          const hasLink = mockResponses.some(
            (m) => m.headers.Link,
          );
          if (hasLink) {
            return HttpResponse.json([], { status: 200 });
          }
          return new HttpResponse(null, { status: 500 });
        };
        const errorOverflow = () => new HttpResponse(null, { status: 500 });

        // Set up MSW handler
        server.use(
          http.all(`${baseUrl}/*`, ({ request }) => recordAndRespond(request, log, pageOverflow)),
        );

        // Also handle requests to the base URL root (for non-account-scoped paths like /session.json)
        server.use(
          http.all(baseUrl, ({ request }) => recordAndRespond(request, log, errorOverflow)),
        );

        // The foreign origin: a real destination the SDK would reach if it followed
        // a redirect or Link there, logged apart from the API origin.
        server.use(
          http.all(`${FOREIGN_ORIGIN}/*`, ({ request }) => recordAndRespond(request, foreignLog, errorOverflow)),
          http.all(FOREIGN_ORIGIN, ({ request }) => recordAndRespond(request, foreignLog, errorOverflow)),
        );

        // Every other listed development host shares the queue and the API
        // log, at any scheme and port, so a request the SDK wrongly sends to
        // one is counted (requestCount) rather than bypassing the mock as an
        // unhandled request that a refusal case would also accept. The base
        // URL's own host is left out: a request to it on another scheme or
        // port must stay unanswered, so a case on a listed base still pins the
        // origin the SDK dialed.
        const apiHost = new URL(baseUrl).hostname;
        const devHostHandlers = (configOverrides.developmentHttpHosts ?? [])
          .map((host) => host.toLowerCase())
          .filter((host) => host !== apiHost)
          .map((host) =>
            http.all(
              new RegExp("^https?://" + host.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "(:\\d+)?/"),
              ({ request }) => recordAndRespond(request, log, pageOverflow),
            ),
          );
        if (devHostHandlers.length > 0) server.use(...devHostHandlers);

        // Create client
        const accountId = tc.pathParams?.accountId as string | undefined;
        const client = createFizzyClient({
          ...(authMode === "cookie"
            ? { auth: new CookieAuth("session_token=test-token") }
            : { accessToken: "test-token" }),
          // The TypeScript client takes its account inside a caller-written base
          // URL, so the runner writes it as a caller must: one escaped segment.
          // The SDK's own account sites (accountId, forAccount) are unit-tested.
          baseUrl: accountId ? `${baseUrl}/${encodePathSegment(accountId)}` : baseUrl,
          enableRetry: shouldEnableRetry(tc, filename),
          // Passed through the SDK's own option. MSW intercepts by the base
          // URL's origin, so a listed host that does not resolve (a nip.io
          // LAN name) still reaches the mock.
          developmentHttpHosts: configOverrides.developmentHttpHosts,
          ...(configOverrides.cacheEnabled ? { enableCache: true } : {}),
          // The probe transport only where a case (or a prior call) carries
          // request options; every other case keeps the default transport.
          ...(tc.requestOptions || tc.priorCalls?.some((prior) => prior.requestOptions) ? { fetch: probeTransport } : {}),
        });

        // Prior calls on the same client, in order. One that fails, or drops
        // the request options it carries, is a fixture error.
        for (const [position, prior] of (tc.priorCalls ?? []).entries()) {
          const sub = priorCase(tc, prior, position);
          const before = log.count;
          const outcome = await dispatch(client, sub);
          if (sub.requestOptions !== undefined && !forwardedOptions.has(sub)) {
            throw new Error(`${sub.name}: the ${prior.operation} arm of dispatch does not forward its requestOptions`);
          }
          if (outcome.error) {
            throw new Error(`Fixture error: ${sub.name} failed: ${outcome.error.name}: ${outcome.error.message}`);
          }
          if (prior.method && log.methods[before] !== prior.method.toUpperCase()) {
            throw new Error(`Fixture error: ${sub.name} expected method ${prior.method.toUpperCase()}, got ${log.methods[before]}`);
          }
        }

        // Dispatch operation
        const { data, error } = await dispatch(client, tc);
        if (tc.requestOptions !== undefined && !forwardedOptions.has(tc)) {
          throw new Error(
            `${tc.name}: the case carries requestOptions, but the ${tc.operation} arm of dispatch does not forward them (pass requestOptionsOf(tc) to its SDK call)`,
          );
        }

        // Check assertions
        for (const assertion of tc.assertions) {
          checkAssertion(assertion, log, foreignLog, data, error, tc);
        }
      }, caseTimeoutMs(tc));
    }
  });
}

// ---------------------------------------------------------------------------
// Assertion checker
// ---------------------------------------------------------------------------

function checkAssertion(
  assertion: Assertion,
  log: RequestLog,
  foreignLog: RequestLog,
  data: unknown,
  error: CaseError | undefined,
  tc: TestCase | undefined,
): void {
  switch (assertion.type) {
    case "requestCount":
      expect(log.count, `requestCount: expected ${assertion.expected}, got ${log.count}`).toBe(
        assertion.expected,
      );
      break;

    case "foreignRequestCount": {
      // Requests the foreign origin received: an exact "expected", or a "max" bound.
      const exact = assertion.expected !== undefined;
      const bound = exact ? assertion.expected : assertion.max;
      if (!Number.isInteger(bound)) {
        throw new Error(`Fixture error: foreignRequestCount needs an integer "expected" or "max", got ${JSON.stringify(bound)}`);
      }
      if (exact) {
        expect(foreignLog.count, `foreignRequestCount: expected ${bound}, got ${foreignLog.count}`).toBe(bound);
      } else {
        expect(foreignLog.count, `foreignRequestCount: expected at most ${bound}, got ${foreignLog.count}`).toBeLessThanOrEqual(bound as number);
      }
      break;
    }

    case "delayBetweenRequests": {
      const min = assertion.min!;
      for (let i = 1; i < log.times.length; i++) {
        const delta = log.times[i]! - log.times[i - 1]!;
        expect(delta, `delayBetweenRequests: gap ${i} was ${delta}ms, expected >= ${min}ms`).toBeGreaterThanOrEqual(
          min,
        );
      }
      break;
    }

    case "statusCode": {
      const expected = assertion.expected as number;
      if (error) {
        expect(error.httpStatus, `statusCode from error`).toBe(expected);
      } else {
        // Success — status was 2xx
        expect(expected >= 200 && expected < 300, `statusCode: got success but expected ${expected}`).toBe(true);
      }
      break;
    }

    case "noError":
      expect(error, `noError: expected no error but got ${error instanceof FizzyError ? error.code : error?.name}: ${error?.message}`).toBeUndefined();
      break;

    case "errorCode": {
      expect(error, `errorCode: expected error with code '${assertion.expected}' but no error was thrown`).toBeDefined();
      // Two codes are classes, not ErrorCode members (the union is closed):
      // outcome_unknown is an OutcomeUnknownError, whose code stays
      // api_error, and not_confirmed a NotConfirmedError, not a FizzyError.
      const code = error instanceof OutcomeUnknownError
        ? "outcome_unknown"
        : error instanceof NotConfirmedError
          ? "not_confirmed"
          : error!.code;
      expect(code, `errorCode`).toBe(assertion.expected);
      break;
    }

    case "errorField": {
      expect(error, `errorField: expected error`).toBeDefined();
      const fieldPath = assertion.path!;
      const actual = (error as any)[fieldPath];
      expect(actual, `errorField ${fieldPath}`).toBe(assertion.expected);
      break;
    }

    case "errorMessage":
      expect(error, `errorMessage: expected error`).toBeDefined();
      expect(error!.message).toContain(assertion.expected as string);
      break;

    case "errorMessageAbsent": {
      // Passes only when the call raised an error none of whose renderings
      // contains expected; no error fails.
      expect(error, `errorMessageAbsent: expected an error`).toBeDefined();
      expect(errorRenderings(error), `errorMessageAbsent: the error renders ${JSON.stringify(assertion.expected)}`).not.toContain(
        assertion.expected as string,
      );
      break;
    }

    case "requestMethod": {
      const index = assertion.index ?? 0;
      expect(log.methods.length, `requestMethod: no request at index ${index}`).toBeGreaterThan(index);
      expect(log.methods[index], `requestMethod[${index}]`).toBe(assertion.expected);
      break;
    }

    case "headerPresent": {
      const headerName = assertion.path!;
      if (assertion.index === undefined) {
        // Un-indexed: the last request, as ever.
        expect(log.lastRequest, `headerPresent: no request captured`).not.toBeNull();
        expect(log.lastRequest!.headers.has(headerName), `headerPresent: expected header '${headerName}'`).toBe(true);
        break;
      }
      const index = assertion.index;
      expect(log.headers.length, `headerPresent: no request at index ${index}`).toBeGreaterThan(index);
      expect(
        log.headers[index]![headerName.toLowerCase()] !== undefined,
        `headerPresent: expected header '${headerName}' on request ${index}`,
      ).toBe(true);
      break;
    }

    case "headerValue": {
      const headerName = assertion.path!;
      if (assertion.index === undefined) {
        // Un-indexed: the last request, as ever.
        expect(log.lastRequest, `headerValue: no request captured`).not.toBeNull();
        expect(log.lastRequest!.headers.get(headerName), `headerValue: ${headerName}`).toBe(assertion.expected as string);
        break;
      }
      const index = assertion.index;
      expect(log.headers.length, `headerValue: no request at index ${index}`).toBeGreaterThan(index);
      expect(log.headers[index]![headerName.toLowerCase()], `headerValue: ${headerName} on request ${index}`).toBe(
        assertion.expected as string,
      );
      break;
    }

    case "requestPath": {
      const expectedPath = assertion.expected as string;
      const index = assertion.index ?? 0;
      expect(log.paths.length, `requestPath: no request at index ${index}`).toBeGreaterThan(index);
      expect(log.paths[index], `requestPath[${index}]`).toBe(expectedPath);
      break;
    }

    case "urlOrigin": {
      if (assertion.expected === "rejected" && tc?.operation.endsWith("Page")) {
        // A page read must fail, not hand out the cross-origin next link: a
        // silent stop after one request is exactly that bug.
        expect(error, `urlOrigin rejected: a page read must raise an error`).toBeDefined();
        expect(log.count, `urlOrigin rejected: at most one request`).toBeLessThanOrEqual(1);
      } else if (assertion.expected === "rejected") {
        // Cross-origin or protocol-downgrade Link was not followed.
        // Either the SDK threw an error or silently stopped paginating — both are valid.
        if (!error) {
          expect(log.count, `urlOrigin rejected: cross-origin Link should not be followed`).toBe(1);
        }
      }
      break;
    }

    case "responseMeta": {
      expect(data, `responseMeta: expected data`).toBeDefined();
      const metaPath = assertion.path!;
      const meta = data as Record<string, unknown>;
      expect(metaPath in meta, `responseMeta: unknown path ${metaPath}`).toBe(true);
      // `{origin}` stands for the mock server's origin: the client's
      // configured base URL's.
      const origin = mockOrigin(tc);
      const expected = typeof assertion.expected === "string"
        ? assertion.expected.replaceAll("{origin}", origin)
        : assertion.expected;
      expect(meta[metaPath], `responseMeta ${metaPath}`).toEqual(expected);
      break;
    }

    case "responseBody": {
      if (assertion.path === undefined) {
        // The whole result. Expected null: the SDK returned no value, which
        // in TypeScript is undefined, and not because the call failed.
        if (assertion.expected === null) {
          expect(error, `responseBody: expected no value, but the call failed: ${error instanceof FizzyError ? error.code : error?.name}: ${error?.message}`).toBeUndefined();
          expect(data, `responseBody: expected no value, got ${JSON.stringify(data)}`).toBeUndefined();
        } else {
          expect(data, `responseBody: expected data`).toBeDefined();
          expect(JSON.parse(JSON.stringify(data)), `responseBody`).toEqual(assertion.expected);
        }
        break;
      }
      expect(data, `responseBody: expected data`).toBeDefined();
      // The SDK's decoded result re-serialized to JSON, read at a dot-separated
      // path (a number indexes an array). TypeScript keeps instants as the
      // strings the server sent, so they compare as strings, exactly.
      let at: unknown = JSON.parse(JSON.stringify(data));
      const walked: string[] = [];
      for (const segment of assertion.path.split(".")) {
        walked.push(segment);
        const container = at as Record<string, unknown> | unknown[] | null;
        const present = Array.isArray(container)
          ? /^\d+$/.test(segment) && Number(segment) < container.length
          : typeof container === "object" && container !== null && Object.prototype.hasOwnProperty.call(container, segment);
        expect(present, `responseBody: no ${walked.join(".")} in ${JSON.stringify(data)}`).toBe(true);
        at = Array.isArray(container) ? container[Number(segment)] : (container as Record<string, unknown>)[segment];
      }
      expect(at, `responseBody ${assertion.path}`).toEqual(assertion.expected);
      break;
    }

    case "headerInjected": {
      const headerName = assertion.path!;
      const expected = String(assertion.expected);
      const index = assertion.index ?? 0;
      expect(log.headers.length, `headerInjected: no request at index ${index} (${log.headers.length} recorded)`).toBeGreaterThan(index);
      const actual = log.headers[index]![headerName.toLowerCase()];
      expect(actual, `headerInjected: expected ${headerName}="${expected}" on request ${index}`).toBe(expected);
      break;
    }

    case "requestHeaderSame": {
      // The header must be on both requests, and `expected` (a boolean) says
      // whether the two values are equal. fetch's Headers joins a repeated
      // header into one value, so a repeat shows up as a joined value,
      // compared whole.
      const headerName = (assertion.path ?? "").toLowerCase();
      const index = assertion.index ?? 0;
      const other = assertion.otherIndex;
      if (other === undefined || typeof assertion.expected !== "boolean" || headerName === "") {
        throw new Error(`Fixture error: requestHeaderSame needs a path, an otherIndex and a boolean expected`);
      }
      expect(log.headers.length, `requestHeaderSame: requests ${index} and ${other}, ${log.headers.length} recorded`).toBeGreaterThan(Math.max(index, other));
      const a = log.headers[index]![headerName];
      const b = log.headers[other]![headerName];
      expect(a, `requestHeaderSame: no ${headerName} on request ${index}`).toBeDefined();
      expect(b, `requestHeaderSame: no ${headerName} on request ${other}`).toBeDefined();
      expect(a === b, `requestHeaderSame: ${headerName} on requests ${index} and ${other} were ${JSON.stringify(a)} and ${JSON.stringify(b)}, expected ${assertion.expected ? "the same" : "different"}`).toBe(assertion.expected);
      break;
    }

    case "headerAbsent": {
      const headerName = (assertion.path ?? "").trim();
      expect(headerName, "headerAbsent needs a header name in path").not.toBe("");
      const index = assertion.index ?? 0;
      expect(log.headers.length, `headerAbsent: no request at index ${index} (${log.headers.length} recorded)`).toBeGreaterThan(index);
      const actual = log.headers[index]![headerName.toLowerCase()];
      expect(actual, `headerAbsent: expected no ${headerName} on request ${index}, got "${actual}"`).toBeUndefined();
      break;
    }

    case "requestScheme": {
      expect(log.lastRequest, `requestScheme: no request captured`).not.toBeNull();
      const url = new URL(log.lastRequest!.url);
      expect(url.protocol).toBe(`${assertion.expected as string}:`);
      break;
    }

    case "requestBodyField": {
      const fieldName = assertion.expected as string;
      // Un-indexed: the last request whose raw body is non-empty (schema.json),
      // parsed; indexed: exactly that request's.
      let at = assertion.index;
      if (at === undefined) {
        for (let i = log.rawBodies.length - 1; i >= 0; i--) {
          if (log.rawBodies[i] !== "") {
            at = i;
            break;
          }
        }
      }
      const raw = at === undefined ? undefined : log.rawBodies[at];
      let lastBody: Record<string, unknown> | undefined;
      if (raw) {
        try {
          lastBody = JSON.parse(raw) as Record<string, unknown>;
        } catch {
          lastBody = undefined;
        }
      }
      expect(lastBody, `requestBodyField: no request body captured${assertion.index === undefined ? "" : ` at index ${assertion.index}`}`).toBeDefined();
      expect(
        fieldName in lastBody!,
        `requestBodyField: expected field '${fieldName}' in body ${JSON.stringify(lastBody)}`,
      ).toBe(true);
      if (Object.prototype.hasOwnProperty.call(assertion, "value")) {
        // Compared as JSON: the recorded body is parsed JSON, so false must be
        // false, not absent, null or true.
        expect(
          (lastBody as Record<string, unknown>)[fieldName],
          `requestBodyField: expected ${fieldName} = ${JSON.stringify(assertion.value)} in body ${JSON.stringify(lastBody)}`,
        ).toStrictEqual(assertion.value);
      }
      break;
    }

    case "requestQueryParam": {
      const index = assertion.index ?? 0;
      expect(log.urls.length, `requestQueryParam: no request at index ${index}`).toBeGreaterThan(index);
      const url = new URL(log.urls[index]!);
      const paramName = assertion.path!;
      if (Array.isArray(assertion.expected)) {
        const expected = (assertion.expected as unknown[]).map(String);
        expect(
          url.searchParams.getAll(paramName),
          `requestQueryParam: expected ${paramName}=${JSON.stringify(expected)}`,
        ).toEqual(expected);
      } else {
        const expected = String(assertion.expected);
        expect(
          url.searchParams.get(paramName),
          `requestQueryParam: expected ${paramName}=${expected}`,
        ).toBe(expected);
      }
      break;
    }

    default:
      throw new Error(`Unknown assertion type: ${assertion.type}`);
  }
}
