/**
 * Executor conformance: checks a {@link RequestExecutor} against the contract
 * the SDK relies on (basecamp-sdk SPEC §13 "Request Executor"), over a loopback HTTP server.
 *
 * Node only (it listens with node:http), and a subpath of its own so the main
 * entry never loads it:
 *
 * ```ts
 * import { runExecutorConformance } from "@37signals/fizzy/executor-conformance";
 * const report = await runExecutorConformance(myExecutor);
 * if (report.failed.length) throw new Error(report.failed.join(", "));
 * ```
 *
 * The executor is driven directly, as the SDK would drive it, with requests to
 * the loopback origin, and through a client built on it for the mapping halves. One that adds credentials, a cache or retries of its
 * own still passes, so long as it keeps the ten promises below. The eleventh
 * case, `errors-pass-through`, checks the SDK's side of the seam instead: it
 * runs on an executor of its own and never calls the one given. The twelfth,
 * `not-modified`, holds an executor that marks a response revalidated to
 * what the mark means; one that never marks passes it. The thirteenth,
 * `not-modified-cache-only`, holds it to never marking a cache-only answer,
 * and the fourteenth, `not-modified-network-only`, to marking a network-only
 * answer only when the server answered it 304. The fifteenth,
 * `read-your-writes`, holds it to sending the SDK's `Fresh-After` as given and
 * never storing an answer that says `Freshness: stale`; one with no store, or
 * one that honours `no-store`, passes it.
 */
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { CacheMissError, isNotModified, retryPolicyFor, type ExecutorRequest, type ExecutorRequestBody, type RequestExecutor } from "../executor.js";
import { createFizzyClient } from "../client.js";
import { FizzyError } from "../errors.js";
import { CACHE_POLICY } from "../cache/cache-policy.js";
import type { RequestOptions } from "../request-options.js";

/** The case names, in the order they run. */
export const EXECUTOR_CONFORMANCE_CASES = [
  "sends-as-given",
  "statuses-pass-through",
  "non-idempotent-once",
  "write-redirect-not-followed",
  "cache-miss",
  "revalidation",
  "error-keeps-stored",
  "redirected-read-whole",
  "streaming-body",
  "cancellation",
  "errors-pass-through",
  "not-modified",
  "not-modified-cache-only",
  "not-modified-network-only",
  "read-your-writes",
] as const;

export type ExecutorConformanceCaseName = (typeof EXECUTOR_CONFORMANCE_CASES)[number];

/**
 * How long one case may take by default, in milliseconds. An executor may
 * resend an idempotent request under its own retry policy (basecamp-sdk SPEC
 * §13 "Request Executor" rule 2), and spends that policy's backoff inside the
 * case: a read-retry policy like Ktor's default (three retries at 1, 2 and 4 s
 * plus up to 1 s of jitter each, ~10 s per failing read) spends ~20 s in
 * `error-keeps-stored`, which reads two 5xx, and less in
 * `statuses-pass-through` and `non-idempotent-once`, whose client reads a
 * 500 or 503. 60 s leaves room for that. An executor whose policy waits longer
 * shortens its backoff for the conformance run (keep the retry rule, shorten
 * the wait), or passes a larger {@link ExecutorConformanceOptions.caseTimeoutMs}.
 */
export const EXECUTOR_CONFORMANCE_CASE_TIMEOUT_MS = 60_000;

export interface ExecutorConformanceResult {
  name: ExecutorConformanceCaseName;
  passed: boolean;
  /** Why it failed (absent when it passed). */
  detail?: string;
}

export interface ExecutorConformanceReport {
  cases: ExecutorConformanceResult[];
  passed: ExecutorConformanceCaseName[];
  failed: ExecutorConformanceCaseName[];
}

export interface ExecutorConformanceOptions {
  /** Run only these cases. */
  only?: readonly ExecutorConformanceCaseName[];
  /**
   * How long one case may take before it fails, in milliseconds (default
   * {@link EXECUTOR_CONFORMANCE_CASE_TIMEOUT_MS}, 60000). An executor that
   * retries an idempotent 5xx on its own spends its backoff inside the case:
   * `error-keeps-stored` reads two, and the client halves of
   * `statuses-pass-through` and `non-idempotent-once` three more, and the
   * budget covers all three cases. When your policy waits longer, shorten its
   * backoff for the conformance run (keep the retry rule, shorten the wait)
   * or pass more.
   */
  caseTimeoutMs?: number;
}

interface Received {
  method: string;
  path: string;
  headers: IncomingMessage["headers"];
  /** Name/value pairs as they arrived, duplicates kept. */
  rawHeaders: string[];
  body: Buffer;
}

type Handler = (received: Received, res: ServerResponse) => void;

class Loopback {
  readonly received: Received[] = [];
  #handler: Handler = (_r, res) => res.writeHead(500).end();
  readonly #server = createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on("data", (c: Buffer) => chunks.push(c));
    req.on("end", () => {
      const received = { method: req.method ?? "", path: req.url ?? "", headers: req.headers, rawHeaders: req.rawHeaders, body: Buffer.concat(chunks) };
      this.received.push(received);
      this.#handler(received, res);
    });
  });
  #origin = "";

  async start(): Promise<void> {
    await new Promise<void>((resolve) => this.#server.listen(0, "127.0.0.1", resolve));
    const { port } = this.#server.address() as AddressInfo;
    this.#origin = `http://127.0.0.1:${port}`;
  }

  reset(handler: Handler): void {
    this.received.length = 0;
    this.#handler = handler;
  }

  url(path: string): string {
    return this.#origin + path;
  }

  async stop(): Promise<void> {
    this.#server.closeAllConnections();
    await new Promise<void>((resolve) => this.#server.close(() => resolve()));
  }
}

class Failure extends Error {}

function check(condition: unknown, detail: string): asserts condition {
  if (!condition) throw new Failure(detail);
}

function request(
  loopback: Loopback,
  init: {
    method: string;
    path: string;
    headers?: Record<string, string>;
    body?: ExecutorRequestBody | null;
    idempotent?: boolean;
    signal?: AbortSignal;
    values?: RequestOptions["values"];
  },
): ExecutorRequest {
  const method = init.method;
  const idempotent = init.idempotent ?? (method === "GET" || method === "PUT" || method === "DELETE");
  return {
    operation: { service: "Conformance", operation: `Conformance${method}`, resourceType: "conformance", isMutation: method !== "GET" },
    method,
    url: loopback.url(init.path),
    headers: new Headers({ Accept: "application/json", "User-Agent": "fizzy-executor-conformance", ...init.headers }),
    body: init.body ?? null,
    idempotent,
    retryPolicy: retryPolicyFor(`Conformance${method}`, idempotent),
    requestOptions: { ...(init.signal ? { signal: init.signal } : {}), ...(init.values ? { values: init.values } : {}) },
    signal: init.signal,
  };
}

/** Every value a header arrived with, one entry per header line. */
function arrivals(received: Received, name: string): string[] {
  const values: string[] = [];
  for (let i = 0; i < received.rawHeaders.length; i += 2) {
    if (received.rawHeaders[i]!.toLowerCase() === name.toLowerCase()) values.push(received.rawHeaders[i + 1]!);
  }
  return values;
}

/** The body sends-as-given's server answers with, to be returned byte for byte. */
const AS_SENT = { ok: true, echo: "as sent", n: 1 };

/**
 * True when a header value is a comma-joined list: a comma outside a
 * parenthesised comment (RFC 9110 §5.6.5), where a User-Agent's product
 * comments may carry their own.
 */
function isJoinedList(value: string): boolean {
  let depth = 0;
  for (const character of value) {
    if (character === "(") depth++;
    else if (character === ")") depth = Math.max(0, depth - 1);
    else if (character === "," && depth === 0) return true;
  }
  return false;
}

const reply = (status: number, body: unknown = {}, headers: Record<string, string> = {}): Handler => (_r, res) => {
  res.writeHead(status, { "Content-Type": "application/json", ...headers });
  res.end(JSON.stringify(body));
};

/** A client on the executor, against the loopback origin (account 999 unless another is named). */
function clientOn(executor: RequestExecutor, loopback: Loopback, accountId = "999") {
  return createFizzyClient({ baseUrl: loopback.url(`/${accountId}`), executor });
}

/** A status reply with a request id (and Retry-After on a 429 or 503). */
const statusReply = (status: number): Handler =>
  reply(status, { error: `status ${status}` }, {
    "X-Request-Id": `req-${status}`,
    ...(status === 429 || status === 503 ? { "Retry-After": "1" } : {}),
  });

/** How many requests at a path (query excluded) reached the server since the last reset. */
function countAt(loopback: Loopback, path: string): number {
  return loopback.received.filter((r) => r.path.split("?")[0] === path).length;
}

/** The SDK error's code and status, for a failure message. */
function surfaced(error: unknown): string {
  return error instanceof FizzyError
    ? `${error.code} (HTTP ${error.httpStatus ?? "none"})`
    : describe(error);
}

/** Collected failures, reported together, so one run names every half that failed. */
function failWith(failures: string[]): void {
  if (failures.length > 0) throw new Failure(failures.join("\n"));
}

// write-redirect-not-followed: every write here is answered with a
// same-origin redirect to WRITE_REDIRECT_LANDED, which answers anything (so a
// followed hop succeeds, and is counted there).
const WRITE_REDIRECT_LANDED = "/write-redirect/landed";
/** The account (and board id) of write-redirect-not-followed's client call, a board update answered 302. */
const WRITE_REDIRECT_ACCOUNT = "302";

/** The board error-keeps-stored reads: 200 with an ETag until the case turns its failure on. */
const STORED_BOARD_ID = "9";
const STORED_ETAG = '"v9"';
const STORED_NAME = "Stored";
/**
 * Written by hand, with a space after each colon and comma, so a body
 * re-serialized from the decoded board (JSON.stringify) is never these bytes.
 */
const STORED_BODY =
  '{"id": "9", "name": "Stored", "all_access": true, ' +
  '"created_at": "2025-01-01T00:00:00Z", "url": "https://app.fizzy.do/1/boards/9"}';
/** The path error-keeps-stored's client reads (account 1), as the generated GetBoard builds it. */
const STORED_BOARD_PATH = `/1/boards/${STORED_BOARD_ID}`;
/** The 5xx statuses error-keeps-stored answers the read with, in order. */
const FAILING_STATUSES = [503, 500] as const;

/** read-your-writes: a board no other case reads (account 1), and the token its update earns. */
const RYW_BOARD_ID = "42";
const RYW_BOARD_PATH = `/1/boards/${RYW_BOARD_ID}`;
const RYW_TOKEN = "v1.conformance-ryw";
const RYW_NAME = "Read your writes";
const RYW_BODY =
  '{"id": "42", "name": "Read your writes", "all_access": true, ' +
  '"created_at": "2025-01-01T00:00:00Z", "url": "https://app.fizzy.do/1/boards/42"}';

// redirected-read-whole: an API read answered with a long-lived 302 and no
// body, to another URL on the same origin carrying a signed-style query.
const REDIRECTED_READ_PATH = "/999/boards/redirected";
const REDIRECTED_READ_TARGET_PATH = "/999/boards/target";
/** Where the read's redirect leads: the target, with a signed-style query the target route requires. */
const REDIRECTED_READ_TARGET = `${REDIRECTED_READ_TARGET_PATH}?sig=conformance`;
/** The target's body: never empty, so an empty body is never the target's. */
const REDIRECTED_READ_BODY = new TextEncoder().encode(
  '{"id": "target", "name": "Target", "all_access": true, "created_at": "2025-01-01T00:00:00Z", "url": "https://app.fizzy.do/999/boards/target"}',
);

/** What a cache-only read through a client came back with. */
type CachedRead = { kind: "hit"; name: string; stored: boolean; body: string } | { kind: "miss" } | { kind: "other"; what: string };

/**
 * Keeps the body bytes the executor returned for the stored board, so a hit
 * is judged by the whole body, byte for byte, not by a decoded field.
 */
function recordingStoredBody(executor: RequestExecutor) {
  let last: Uint8Array | undefined;
  const recording: RequestExecutor = async (r) => {
    const response = await executor(r);
    if (new URL(r.url).pathname === STORED_BOARD_PATH) last = new Uint8Array(await response.clone().arrayBuffer());
    return response;
  };
  return { executor: recording, take: () => { const body = last; last = undefined; return body; } };
}

const STORED_BYTES = new TextEncoder().encode(STORED_BODY);

async function cachedRead(client: ReturnType<typeof clientOn>, bodies: ReturnType<typeof recordingStoredBody>): Promise<CachedRead> {
  bodies.take();
  try {
    const board = await client.boards.get(STORED_BOARD_ID, { values: { [CACHE_POLICY]: "cache-only" } });
    const body = bodies.take();
    const stored = body !== undefined && body.length === STORED_BYTES.length && body.every((b, i) => b === STORED_BYTES[i]);
    const text = body === undefined ? "no body" : JSON.stringify(new TextDecoder().decode(body).slice(0, 200));
    return { kind: "hit", name: String(board.name), stored, body: text };
  } catch (error) {
    if (error instanceof FizzyError && error.code === "cache_miss") return { kind: "miss" };
    return { kind: "other", what: error instanceof FizzyError ? `surfaced ${surfaced(error)}` : `threw ${describe(error)}` };
  }
}

/** True when the request's Cache-Control carries the only-if-cached directive. */
function carriesOnlyIfCached(received: Received): boolean {
  return String(received.headers["cache-control"] ?? "")
    .toLowerCase()
    .split(",")
    .some((directive) => directive.trim() === "only-if-cached");
}

/** Every request that reached the server carried only-if-cached. */
function checkAllOnlyIfCached(loopback: Loopback): void {
  for (const received of loopback.received) {
    check(carriesOnlyIfCached(received), `${received.path} reached the server without only-if-cached`);
  }
}

/** The request option that asks for a cache-only read. */
const ONLY_IF_CACHED: RequestOptions = { headers: { "Cache-Control": "only-if-cached" } };

/** A thrown value as text, best-effort: a failure to describe a failure must never replace it. */
function renderThrown(value: unknown): string {
  try {
    return String(value);
  } catch {
    return "a thrown value that cannot be rendered as text";
  }
}

async function rejection(promise: Promise<unknown>): Promise<unknown> {
  try {
    await promise;
  } catch (error) {
    return error;
  }
  return undefined;
}

type CaseFn = (executor: RequestExecutor, loopback: Loopback) => Promise<void>;

const CASES: Record<ExecutorConformanceCaseName, CaseFn> = {
  /** Method, URL (query included), caller headers and a JSON body arrive as handed over, once; the response comes back readable. */
  async "sends-as-given"(executor, loopback) {
    loopback.reset(reply(200, AS_SENT, { "X-Conformance-Echo": "back" }));
    const body = new TextEncoder().encode('{"name":"as given"}');
    const response = await executor(
      request(loopback, {
        method: "PUT",
        path: "/conformance/items/1.json?page=2&q=a%20b",
        headers: { "X-Conformance": "kept", "Content-Type": "application/json" },
        body: { source: body, length: body.length, contentType: "application/json" },
      }),
    );
    check(loopback.received.length === 1, `expected 1 request at the server, saw ${loopback.received.length}`);
    const got = loopback.received[0]!;
    check(got.method === "PUT", `method arrived as ${got.method}`);
    check(got.path === "/conformance/items/1.json?page=2&q=a%20b", `path arrived as ${got.path}`);
    check(got.headers["x-conformance"] === "kept", "the caller header X-Conformance did not arrive");
    // The request's headers are the complete set: each is set, never appended to.
    // Accept and Content-Type arrive exactly once and unchanged.
    for (const [name, value] of [
      ["Accept", "application/json"],
      ["Content-Type", "application/json"],
    ] as const) {
      const seen = arrivals(got, name);
      check(
        seen.length === 1 && seen[0] === value,
        `${name} should arrive exactly once as ${JSON.stringify(value)}, arrived as ${JSON.stringify(seen)}`,
      );
    }
    // User-Agent arrives exactly once. The executor may replace it with the
    // app's own (ideally keeping the SDK's token), but not add a second one,
    // which a fetch stack folds into one comma-joined line.
    const agents = arrivals(got, "User-Agent");
    check(
      agents.length === 1 && agents[0] !== "" && !isJoinedList(agents[0]!),
      `User-Agent should arrive exactly once, arrived as ${JSON.stringify(agents)}`,
    );
    check(String(got.headers["content-type"]).startsWith("application/json"), `Content-Type arrived as ${got.headers["content-type"]}`);
    check(got.body.toString("utf8") === '{"name":"as given"}', `body arrived as ${JSON.stringify(got.body.toString("utf8"))}`);
    check(response.status === 200, `returned status ${response.status}`);
    check(response.headers.get("X-Conformance-Echo") === "back", "the response header X-Conformance-Echo did not come back");
    const text = await response.text();
    check(text === JSON.stringify(AS_SENT), `the response body came back as ${JSON.stringify(text.slice(0, 200))}, not as sent`);
  },

  /**
   * Each status comes back as a Response with its status and headers, not
   * thrown; and a client on the executor maps each as the SDK's status mapping does.
   */
  async "statuses-pass-through"(executor, loopback) {
    for (const status of [304, 401, 403, 404, 422, 429, 500, 503]) {
      const headers: Record<string, string> = status === 429 || status === 503 ? { "Retry-After": "7" } : {};
      loopback.reset((_r, res) => {
        res.writeHead(status, { "Content-Type": "application/json", ...headers });
        res.end(status === 304 ? undefined : JSON.stringify({ error: `status ${status}` }));
      });
      let response: Response;
      try {
        // Not idempotent, so an executor that retries on its own still answers on the first reply.
        response = await executor(request(loopback, { method: "GET", path: `/conformance/status/${status}`, idempotent: false }));
      } catch (error) {
        throw new Failure(`a ${status} was thrown (${describe(error)}) instead of returned`);
      }
      check(response.status === status, `a ${status} came back as ${response.status}`);
      if (headers["Retry-After"]) {
        check(response.headers.get("Retry-After") === "7", `a ${status}'s Retry-After did not come back`);
      }
    }

    const client = clientOn(executor, loopback);
    // A 304 is api_error: the SDK over an executor sent no validator of its
    // own, so an executor with a cache answers its own revalidation as the stored 200.
    const expected: Array<[number, string]> = [
      [304, "api_error"], [401, "auth_required"], [403, "forbidden"], [404, "not_found"], [422, "validation"],
      [429, "rate_limit"], [500, "api_error"], [503, "api_error"],
    ];
    // The server sends Retry-After on 403, 429 and 503: one second on 429
    // and 503, so an executor that retries an idempotent GET on its own
    // waits briefly; seven on a 403, which nothing retries.
    const retryAfter: Record<number, number> = { 403: 7, 429: 1, 503: 1 };
    for (const [status, code] of expected) {
      const after = retryAfter[status];
      // Fizzy's status mapper reads Retry-After on a 429 only.
      const expectedAfter = status === 429 ? after : undefined;
      loopback.reset((_r, res) => {
        res.writeHead(status, { "Content-Type": "application/json", ...(after ? { "Retry-After": String(after) } : {}) });
        res.end(status === 304 ? undefined : JSON.stringify({ error: `status ${status}` }));
      });
      const error = await rejection(client.boards.get("1"));
      check(error instanceof FizzyError, `a client on the executor did not raise a FizzyError for a ${status} (${describe(error)})`);
      check(error.code === code, `a client on the executor mapped a ${status} to ${error.code}, expected ${code}`);
      check(error.httpStatus === status, `a client on the executor reported http status ${error.httpStatus} for a ${status}`);
      check(
        error.retryAfter === expectedAfter,
        `a client on the executor reported retryAfter ${error.retryAfter} for a ${status}, expected ${expectedAfter}`,
      );
    }
  },

  /** A request marked not idempotent reaches the server once, whatever comes back, and its 503 comes back as a response. */
  async "non-idempotent-once"(executor, loopback) {
    loopback.reset(reply(503, { error: "busy" }, { "Retry-After": "0" }));
    let outcome = "returned";
    let status: number | undefined;
    try {
      status = (await executor(request(loopback, { method: "POST", path: "/conformance/create", idempotent: false }))).status;
    } catch (error) {
      outcome = `threw ${describe(error)}`;
    }
    check(loopback.received.length === 1, `a non-idempotent POST answered 503 reached the server ${loopback.received.length} times (${outcome})`);
    // The server received the write: a throw would surface as the executor's
    // own error instead of the 503 the server sent, hiding that it arrived.
    check(status === 503, `a non-idempotent POST the server answered 503 should come back as a 503 response, but ${outcome === "returned" ? `came back as ${status}` : outcome}`);

    let executes = 0;
    const counted: RequestExecutor = (r) => {
      executes++;
      return executor(r);
    };
    loopback.reset(reply(503, { error: "busy" }, { "Retry-After": "0" }));
    const getError = await rejection(clientOn(counted, loopback).boards.get("1"));
    check(executes === 1, `a client on the executor made ${executes} executes for one idempotent GET answered 503`);
    check(
      getError instanceof FizzyError && getError.httpStatus === 503,
      `a client on the executor should fail an idempotent GET the server kept answering 503 with its 503, but ${getError === undefined ? "it succeeded" : `it surfaced ${describe(getError)}`}`,
    );
  },

  /**
   * A write answered by a same-origin redirect, direct (a PUT answered 302, a
   * POST answered 307) and through a client (a board update answered 302).
   * The executor returns the 3xx (or rejects with the SDK's own `api_error`
   * carrying it, as `defaultExecutor` does) and sends nothing to its Location
   * (basecamp-sdk SPEC §13 "Request Executor" rule 4, "Redirect Handling"): a
   * followed write is a different write (a PATCH resent to another board) or
   * a bodiless GET whose 200 reads as the write's success. Any request at the
   * Location counts, whatever its method. The 3xx (or the api_error) keeps
   * the server's X-Request-Id, and the client's api_error carries it as its
   * request id.
   */
  async "write-redirect-not-followed"(executor, loopback) {
    const clientPath = `/${WRITE_REDIRECT_ACCOUNT}/boards/${WRITE_REDIRECT_ACCOUNT}`;
    loopback.reset((received, res) => {
      const path = received.path.split("?")[0];
      if (path === "/write-redirect/put" || path === clientPath) {
        res.writeHead(302, { Location: WRITE_REDIRECT_LANDED, "X-Request-Id": "req-302" });
        res.end();
      } else if (path === "/write-redirect/post") {
        res.writeHead(307, { Location: WRITE_REDIRECT_LANDED, "X-Request-Id": "req-307" });
        res.end();
      } else if (path === WRITE_REDIRECT_LANDED) {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(STORED_BODY);
      } else {
        res.writeHead(404).end();
      }
    });
    const failures: string[] = [];
    for (const [method, path, status] of [["PUT", "/write-redirect/put", 302], ["POST", "/write-redirect/post", 307]] as const) {
      const before = countAt(loopback, WRITE_REDIRECT_LANDED);
      const body = new TextEncoder().encode('{"name":"redirected"}');
      const idempotent = method === "PUT";
      const built = request(loopback, {
        method,
        path,
        headers: { "Content-Type": "application/json" },
        body: { source: body, length: body.length, contentType: "application/json" },
        idempotent,
      });
      const redirected = `Redirected${method}`;
      try {
        const response = await executor({
          ...built,
          operation: { service: "Conformance", operation: redirected, resourceType: "conformance", isMutation: true },
          retryPolicy: retryPolicyFor(redirected, idempotent),
        });
        await response.arrayBuffer().catch(() => undefined);
        if (response.status !== status) {
          failures.push(`${method} answered ${status}: executor returned ${response.status}, not the ${status}`);
        } else if (response.headers.get("X-Request-Id") !== `req-${status}`) {
          failures.push(`${method} answered ${status}: the returned ${status} carries X-Request-Id ${response.headers.get("X-Request-Id") ?? "none"}, not the server's req-${status}`);
        }
      } catch (error) {
        // The SDK's own verdict on an unfollowed write redirect (defaultExecutor
        // rejects rather than resolves, since a browser hides a write's
        // redirect), which a client surfaces as it is. Any other throw fails.
        if (!(error instanceof FizzyError && error.code === "api_error" && error.httpStatus === status)) {
          failures.push(`${method} answered ${status}: executor threw ${describe(error)} instead of returning the ${status}`);
        } else if (error.requestId !== `req-${status}`) {
          failures.push(`${method} answered ${status}: the api_error carries request id ${error.requestId ?? "none"}, not the server's req-${status}`);
        }
      }
      const sent = countAt(loopback, path);
      if (sent !== 1) failures.push(`${method} answered ${status} reached the server ${sent} times, not once`);
      const followed = countAt(loopback, WRITE_REDIRECT_LANDED) - before;
      if (followed !== 0) {
        failures.push(`${method} answered ${status} was followed: ${followed} request(s) reached its Location; a write's redirect is returned, never followed`);
      }
    }

    let executes = 0;
    const counted: RequestExecutor = (r) => {
      executes++;
      return executor(r);
    };
    const before = countAt(loopback, WRITE_REDIRECT_LANDED);
    try {
      await clientOn(counted, loopback, WRITE_REDIRECT_ACCOUNT).boards.update(WRITE_REDIRECT_ACCOUNT, { name: "redirected" });
      failures.push("client: a board update answered 302 succeeded");
    } catch (error) {
      if (!(error instanceof FizzyError)) {
        failures.push(`client: a board update answered 302 threw ${describe(error)}, not api_error 302`);
      } else if (error.code !== "api_error" || error.httpStatus !== 302) {
        failures.push(`client: a board update answered 302 surfaced as ${surfaced(error)}, not api_error 302`);
      } else if (error.requestId !== "req-302") {
        failures.push(`client: the api_error 302 carries request id ${error.requestId ?? "none"}, not the server's req-302`);
      }
    }
    if (executes !== 1) failures.push(`client: ${executes} executes for one update, not 1`);
    const sent = countAt(loopback, clientPath);
    if (sent !== 1) failures.push(`client: the update reached the server ${sent} times, not once`);
    const followed = countAt(loopback, WRITE_REDIRECT_LANDED) - before;
    if (followed !== 0) failures.push(`client: the update's 302 was followed: ${followed} request(s) reached its Location`);
    failWith(failures);
  },

  /**
   * An only-if-cached request the executor cannot answer ends in CacheMissError
   * or a 504, sent at most once, and any send that reaches the server carries
   * only-if-cached. An executor may answer a miss from its own store without
   * sending; one that sends the read without the directive fails even if it
   * then reports the miss, since the server answered it as a full read.
   */
  async "cache-miss"(executor, loopback) {
    // The server answers 504 only to a request carrying only-if-cached, so an
    // executor that drops the directive gets a 200 back and fails.
    const onlyIfCachedMiss: Handler = (received, res) => {
      if (carriesOnlyIfCached(received)) {
        reply(504, { error: "not cached" })(received, res);
      } else {
        reply(200, { id: 1, name: "sent without only-if-cached", status: "active", created_at: "2025-01-01T00:00:00Z", updated_at: "2025-01-01T00:00:00Z" })(received, res);
      }
    };
    loopback.reset(onlyIfCachedMiss);
    let outcome: string;
    try {
      const response = await executor(
        request(loopback, {
          method: "GET",
          path: `/conformance/uncached/${Date.now()}`,
          headers: { "Cache-Control": "only-if-cached" },
        }),
      );
      outcome = `returned ${response.status}`;
      check(response.status === 504, `an uncached only-if-cached request ${outcome}, expected 504 or CacheMissError`);
    } catch (error) {
      if (error instanceof Failure) throw error;
      check(
        error instanceof CacheMissError || (error instanceof Error && error.name === "CacheMissError"),
        `an uncached only-if-cached request threw ${describe(error)}, expected CacheMissError or a 504`,
      );
    }
    check(loopback.received.length <= 1, `an only-if-cached request reached the server ${loopback.received.length} times`);
    checkAllOnlyIfCached(loopback);

    loopback.reset(onlyIfCachedMiss);
    const error = await rejection(
      clientOn(executor, loopback).boards.get(String(Date.now()), ONLY_IF_CACHED),
    );
    check(
      error instanceof FizzyError && error.code === "cache_miss",
      `a client on the executor surfaced ${error instanceof FizzyError ? error.code : describe(error)} for a cache-only miss, expected cache_miss`,
    );
    check(loopback.received.length <= 1, `a client's cache-only read reached the server ${loopback.received.length} times`);
    checkAllOnlyIfCached(loopback);
    // A miss is final: resending a cache-only read finds the same empty cache.
    check(!(error instanceof FizzyError) || !error.retryable, "a client on the executor surfaced its cache-only miss as retryable");
  },

  /**
   * The server answers a read with 200 and ETag "v1", and the same read carrying
   * If-None-Match: "v1" with a bodiless 304. A client on the executor reads it
   * twice, and both reads succeed with the body: an executor that sends
   * validators resolves the 304 from its own cache as the stored 200, and a
   * raw 304 handed back fails the read.
   */
  async revalidation(executor, loopback) {
    const board = { id: "7", name: "Revalidated", all_access: true, created_at: "2025-01-01T00:00:00Z", url: loopback.url("/999/boards/7") };
    loopback.reset((received, res) => {
      if (received.headers["if-none-match"] === '"v1"') {
        res.writeHead(304, { ETag: '"v1"' });
        res.end();
      } else {
        res.writeHead(200, { "Content-Type": "application/json", ETag: '"v1"' });
        res.end(JSON.stringify(board));
      }
    });
    const client = clientOn(executor, loopback);
    for (const read of ["first", "second"]) {
      let got: { id?: string; name?: string };
      try {
        got = await client.boards.get("7");
      } catch (error) {
        const how = error instanceof FizzyError ? `${error.code} (http ${error.httpStatus})` : describe(error);
        throw new Failure(`the ${read} read failed with ${how}; an executor that sends If-None-Match must answer its 304 with the stored 200`);
      }
      check(got.id === "7" && got.name === "Revalidated", `the ${read} read came back without the body (${JSON.stringify(got)})`);
    }
  },

  /**
   * A board read stored, then the same read answered 503 (then 500), through
   * a client, as `observe` reads: network-only to fetch, cache-only to read
   * what is stored. The 5xx surfaces as `api_error` and leaves the stored
   * copy alone (basecamp-sdk SPEC §13 "Request Executor" rule 3): an executor
   * that answered the cache-only read before the 5xx answers it the same
   * after, not with the error and not with a miss. A hit is the body the
   * server sent, byte for byte, as the executor returned it. One that stores
   * nothing (a cache-only miss after the first read) must still miss after the
   * 5xx, not serve the error it stored.
   */
  /**
   * basecamp-sdk SPEC §13 "Read-Your-Writes Tokens", through a client: an
   * update answered with a Fresh-After token, then a read of the same board,
   * which must reach the server carrying that token exactly once. The server
   * answers it 200 with an ETag, `Freshness: stale` and `Cache-Control:
   * private, no-store`, and the read returns that body. A cache-only read of
   * the board must then miss: an executor that stored the stale answer fails.
   * One with no store, or one that honours no-store, passes.
   */
  async "read-your-writes"(executor, loopback) {
    loopback.reset((received, res) => {
      if (carriesOnlyIfCached(received)) return reply(504, { error: "not cached" })(received, res);
      if (received.path.split("?")[0] !== RYW_BOARD_PATH) return void res.writeHead(404).end();
      if (received.method === "PATCH") {
        res.writeHead(200, { "Content-Type": "application/json", "Fresh-After": RYW_TOKEN });
        return void res.end(RYW_BODY);
      }
      res.writeHead(200, {
        "Content-Type": "application/json",
        ETag: '"ryw-stale"',
        Freshness: "stale",
        "Cache-Control": "private, no-store",
      });
      res.end(RYW_BODY);
    });
    const client = clientOn(executor, loopback, "1");
    try {
      await client.boards.update(RYW_BOARD_ID, { name: RYW_NAME });
    } catch (error) {
      throw new Failure(`the update failed: ${surfaced(error)}`);
    }
    const failures: string[] = [];
    try {
      const board = await client.boards.get(RYW_BOARD_ID);
      if (board.name !== RYW_NAME) failures.push(`the read came back as ${board.name}, not the body the server sent`);
    } catch (error) {
      throw new Failure(`the read failed: ${surfaced(error)}`);
    }
    const reads = loopback.received.filter((r) => r.method === "GET" && r.path.split("?")[0] === RYW_BOARD_PATH);
    const read = reads[0];
    if (!read) {
      failures.push("the read never reached the server");
    } else {
      const tokens = arrivals(read, "fresh-after");
      if (tokens.length !== 1 || tokens[0] !== RYW_TOKEN) {
        failures.push(`the read reached the server with Fresh-After ${JSON.stringify(tokens)}, not ${RYW_TOKEN} exactly once`);
      }
    }
    try {
      const cached = await client.boards.get(RYW_BOARD_ID, { values: { [CACHE_POLICY]: "cache-only" } });
      failures.push(`the cache-only read after it was a hit (${String(cached.name)}): the executor stored an answer that said Freshness: stale`);
    } catch (error) {
      if (!(error instanceof FizzyError && error.code === "cache_miss")) {
        failures.push(`the cache-only read after it surfaced ${surfaced(error)}, not cache_miss`);
      }
    }
    failWith(failures);
  },

  async "error-keeps-stored"(executor, loopback) {
    let failingStatus: number | undefined;
    loopback.reset((received, res) => {
      // RFC 9111 §5.2.1.7: nothing is stored here, so only-if-cached is a 504.
      if (carriesOnlyIfCached(received)) return reply(504, { error: "not cached" })(received, res);
      if (received.path.split("?")[0] !== STORED_BOARD_PATH) return void res.writeHead(404).end();
      // Once the case says so, every read that reaches the server is a 5xx, conditional or not.
      if (failingStatus !== undefined) return statusReply(failingStatus)(received, res);
      if (received.headers["if-none-match"] === STORED_ETAG) {
        res.writeHead(304, { ETag: STORED_ETAG });
        return void res.end();
      }
      res.writeHead(200, { "Content-Type": "application/json", ETag: STORED_ETAG, "Cache-Control": "max-age=3600" });
      res.end(STORED_BODY);
    });
    const bodies = recordingStoredBody(executor);
    const client = clientOn(bodies.executor, loopback, "1");
    const networkOnly = { values: { [CACHE_POLICY]: "network-only" } } as const;
    const failures: string[] = [];
    try {
      try {
        const board = await client.boards.get(STORED_BOARD_ID, networkOnly);
        if (board.name !== STORED_NAME) failures.push(`the first read came back as ${board.name}`);
      } catch (error) {
        throw new Failure(`the first read failed: ${surfaced(error)}`);
      }
      let stores: boolean;
      const first = await cachedRead(client, bodies);
      if (first.kind === "hit") {
        stores = true;
        if (first.name !== STORED_NAME) failures.push(`the cache-only read after the first read came back as ${first.name}`);
        else if (!first.stored) failures.push(`the cache-only read after the first read came back with ${first.body}, not the stored body the server sent`);
      } else if (first.kind === "miss") {
        stores = false;
      } else {
        failWith([...failures, `the cache-only read after the first read ${first.what}, not the stored copy or cache_miss`]);
        return;
      }
      for (const status of FAILING_STATUSES) {
        failingStatus = status;
        try {
          await client.boards.get(STORED_BOARD_ID, networkOnly);
          failures.push(`${status}: the read answered ${status} succeeded`);
        } catch (error) {
          if (!(error instanceof FizzyError)) {
            failures.push(`${status}: the read threw ${describe(error)}, not api_error ${status}`);
          } else if (error.code !== "api_error" || error.httpStatus !== status) {
            failures.push(`${status}: the read surfaced ${surfaced(error)}, not api_error ${status}`);
          }
        }
        const after = await cachedRead(client, bodies);
        if (after.kind === "hit" && (!stores || after.name !== STORED_NAME)) {
          failures.push(`${status}: the cache-only read after it came back as ${after.name}, not the stored copy`);
        } else if (after.kind === "hit" && !after.stored) {
          failures.push(`${status}: the cache-only read after it came back with ${after.body}, not the stored body the server sent`);
        } else if (after.kind === "miss" && stores) {
          failures.push(`${status}: the cache-only read after it missed: the ${status} removed the stored copy, which a 5xx leaves alone`);
        } else if (after.kind === "other") {
          failures.push(`${status}: the cache-only read after it ${after.what}: the ${status} replaced the stored copy`);
        }
      }
    } finally {
      failingStatus = undefined;
    }
    failWith(failures);
  },

  /**
   * A board read as the SDK sends a generated read (GetBoard: its operation,
   * headers and retry policy, default policy), answered with a long-lived 302
   * and no body to another URL on the same origin carrying a signed-style
   * query, executed three times, so an executor that stores the first answer
   * serves the later ones from its store. Each answer is the redirect itself
   * (its 302, and a Location resolving to the target, query included) or the
   * target's 200 with exactly the target's body (the executor followed it). A
   * 2xx with any other body is what the SDK hands the caller as the read's
   * answer: an executor that keeps the redirect's empty body under the read's
   * URL as a 2xx serves an empty answer. (basecamp-sdk builds this case on a
   * download's first hop; Fizzy has no download flow, so it is an API read.)
   */
  async "redirected-read-whole"(executor, loopback) {
    loopback.reset((received, res) => {
      const path = received.path.split("?")[0];
      if (path === REDIRECTED_READ_PATH) {
        res.writeHead(302, { Location: REDIRECTED_READ_TARGET, "Cache-Control": "max-age=3600", "Content-Length": "0" });
        res.end();
      } else if (received.path === REDIRECTED_READ_TARGET) {
        res.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "max-age=3600", ETag: '"vtarget"' });
        res.end(Buffer.from(REDIRECTED_READ_BODY));
      } else {
        res.writeHead(404).end();
      }
    });
    const target = Buffer.from(REDIRECTED_READ_BODY);
    const failures: string[] = [];
    for (const read of [1, 2, 3]) {
      const label = `read ${read}`;
      // As the client builds a generated read for an executor: its operation,
      // the SDK's headers, GetBoard's retry policy, no options, a signal.
      const probe: ExecutorRequest = {
        operation: { service: "Board", operation: "GetBoard", resourceType: "board", isMutation: false },
        method: "GET",
        url: loopback.url(REDIRECTED_READ_PATH),
        headers: new Headers({ Accept: "application/json", "Content-Type": "application/json", "User-Agent": "fizzy-executor-conformance" }),
        body: null,
        idempotent: true,
        retryPolicy: retryPolicyFor("GetBoard", true),
        requestOptions: {},
        signal: new AbortController().signal,
      };
      let response: Response;
      try {
        response = await executor(probe);
      } catch (error) {
        failures.push(`${label}: execute threw ${describe(error)}`);
        continue;
      }
      const body = Buffer.from(await response.arrayBuffer().catch(() => new ArrayBuffer(0)));
      if (response.status >= 300 && response.status <= 399) {
        // The redirect as the server sent it: its 302, and a Location that
        // resolves, against the read's URL, to the target on this origin, query included.
        const location = response.headers.get("Location") ?? "";
        let resolved: string | undefined;
        try {
          resolved = location === "" ? undefined : new URL(location, probe.url).href;
        } catch {
          resolved = undefined;
        }
        if (response.status !== 302 || resolved !== new URL(loopback.url(REDIRECTED_READ_TARGET)).href) {
          failures.push(`${label}: returned ${response.status} with Location ${location === "" ? "missing" : location}, not the redirect the server sent`);
        }
      } else if (response.status >= 200 && response.status <= 299) {
        if (!body.equals(target)) {
          failures.push(`${label}: returned ${response.status} with ${body.length} bytes that are not the target's body; a redirect's empty body kept as a ${response.status} is handed to the caller as the read's answer`);
        }
      } else {
        failures.push(`${label}: returned ${response.status}, not the redirect or the target`);
      }
    }
    failWith(failures);
  },

  /**
   * A 1 MiB stream body is pulled and sent whole and in order, with its content
   * type; progress is checked only when the executor declares
   * `supportsUploadProgress`.
   */
  async "streaming-body"(executor, loopback) {
    loopback.reset(reply(201, { stored: true }));
    const chunks = Array.from({ length: 16 }, (_, i) => new Uint8Array(64 * 1024).fill(i + 1)); // 1 MiB, in order
    const total = chunks.reduce((n, c) => n + c.length, 0);
    let opened = 0;
    const reports: number[] = [];
    const source = (): ReadableStream<Uint8Array> => {
      opened++;
      let i = 0;
      return new ReadableStream<Uint8Array>({
        pull(controller) {
          const next = chunks[i++];
          if (next) controller.enqueue(next);
          else controller.close();
        },
      });
    };
    const response = await executor(
      request(loopback, {
        method: "POST",
        path: "/conformance/upload",
        headers: { "Content-Type": "application/octet-stream" },
        idempotent: false,
        body: { source, length: total, contentType: "application/octet-stream", onProgress: (sent) => reports.push(sent) },
      }),
    );
    check(response.status === 201, `the upload returned ${response.status}`);
    check(loopback.received.length === 1, `the upload reached the server ${loopback.received.length} times`);
    const got = loopback.received[0]!;
    check(got.body.length === total, `the server received ${got.body.length} of ${total} bytes`);
    const expected = Buffer.concat(chunks.map((c) => Buffer.from(c)));
    check(got.body.equals(expected), "the bytes the server received differ from the stream's");
    check(got.headers["content-type"] === "application/octet-stream", `Content-Type arrived as ${got.headers["content-type"]}`);
    check(opened >= 1, "the stream source was never opened");
    // Progress is a declared capability: checked only when the executor says it reports.
    if (executor.supportsUploadProgress === true) {
      check(reports.length > 0, "the executor declares supportsUploadProgress and never called onProgress");
      check(reports.at(-1) === total, `the last progress report said ${reports.at(-1)} of ${total} bytes sent`);
    }
  },

  /**
   * Aborting the request's signal while the server holds the answer rejects the
   * call promptly, nothing resolves, and the exchange ends at the server: an
   * executor that only stops waiting, leaving its send running, still holds
   * the connection and whatever the server does with the request.
   */
  async cancellation(executor, loopback) {
    let arrived!: () => void;
    const arrival = new Promise<void>((resolve) => { arrived = resolve; });
    // Counted per arrival: an executor that sends the held request more than
    // once must end every send, not just one.
    let arrivals = 0;
    let closures = 0;
    let closedOne = () => {};
    const held: ServerResponse[] = [];
    loopback.reset((received, res) => {
      held.push(res);
      if (received.path === "/conformance/hang") {
        arrivals++;
        // 'close' before the reply ended: the client gave up the exchange.
        res.on("close", () => { if (!res.writableEnded) { closures++; closedOne(); } });
        arrived();
      }
    });
    try {
      const controller = new AbortController();
      const pending = executor(request(loopback, { method: "GET", path: "/conformance/hang", signal: controller.signal })).then(
        (response) => ({ settled: "resolved" as const, detail: `status ${response.status}` }),
        (error: unknown) => ({ settled: "rejected" as const, detail: describe(error), error }),
      );
      await arrival;
      controller.abort();
      const outcome = await withTimeout(pending, 2000, "the call was still pending 2s after its signal aborted");
      check(outcome.settled === "rejected", `the aborted call resolved (${outcome.detail})`);
      const error = "error" in outcome ? outcome.error : undefined;
      check(
        error === controller.signal.reason || (error instanceof Error && error.name === "AbortError"),
        `the aborted call rejected with ${outcome.detail}, not the platform's cancellation`,
      );
      const allClosed = new Promise<void>((resolve) => {
        closedOne = () => { if (closures >= arrivals) resolve(); };
        closedOne();
      });
      await withTimeout(allClosed, 2000, "executor: cancelling the call left the request open at the server");
      // Nothing is in flight here: the signal is aborted before the call, so there is nothing to hold.
      const mapped = await rejection(clientOn(executor, loopback).boards.get("1", { signal: AbortSignal.abort() }));
      check(mapped !== undefined, "a client on the executor resolved a call whose signal was already aborted");
      check(!(mapped instanceof FizzyError), `a client on the executor wrapped a cancellation as ${describe(mapped)}`);
    } finally {
      // Released only after the verdict, so an executor's detached send finishes instead of leaking.
      for (const res of held) {
        if (!res.writableEnded && !res.destroyed) reply(200, {})({} as Received, res);
      }
    }
  },

  /**
   * An error of the suite's own type, thrown by a suite-owned executor, reaches
   * the caller of a client on it as that same instance, unwrapped (basecamp-sdk SPEC §13
   * "The executor's own errors are the app's"). The SDK's side of the seam, as
   * the app links it: the given executor is not called.
   */
  async "errors-pass-through"(_executor, loopback) {
    const thrown = new SuiteExecutorError();
    const throwing: RequestExecutor = async () => { throw thrown; };
    const error = await rejection(clientOn(throwing, loopback).boards.get("1"));
    check(error !== undefined, "a client on an executor that throws resolved the call");
    check(
      error === thrown,
      `a client on the executor surfaced ${describe(error)} for the executor's own error, not that same instance${
        error instanceof FizzyError && error.cause === thrown ? " (it was wrapped)" : ""
      }`,
    );
  },

  /**
   * The notModified flag (basecamp-sdk SPEC §13 "Revalidated responses"),
   * never required: a resource (ETag "v8") is executed twice directly, and a
   * response carrying `markNotModified` must be a revalidation. During that
   * execute the server received a request for the resource, the last of them
   * carried its ETag as If-None-Match and was answered 304 (an only-if-cached
   * request is answered 504, validator or not), and the response is the 200
   * with the stored body. An executor that never marks a
   * response passes.
   */
  async "not-modified"(executor, loopback) {
    const probed = { id: "8", name: "Probed", all_access: true, created_at: "2025-01-01T00:00:00Z", url: loopback.url("/999/boards/8") };
    const PROBE_PATH = "/999/boards/8.json";
    // The status the server answered each request with, by arrival. Like the
    // policy probes' fixtures (and the other SDKs' suites), an only-if-cached
    // request is a 504 whatever validator it carries: no 304 confirmed it.
    const answered: number[] = [];
    loopback.reset((received, res) => {
      if (carriesOnlyIfCached(received)) {
        answered.push(504);
        res.writeHead(504);
        res.end();
      } else if (received.headers["if-none-match"] === '"v8"') {
        answered.push(304);
        res.writeHead(304, { ETag: '"v8"' });
        res.end();
      } else {
        answered.push(200);
        res.writeHead(200, { "Content-Type": "application/json", ETag: '"v8"' });
        res.end(JSON.stringify(probed));
      }
    });
    for (const probe of ["first", "second"]) {
      const before = loopback.received.length;
      const response = await executor(request(loopback, { method: "GET", path: PROBE_PATH }));
      if (!isNotModified(response)) continue;
      // A flag hides a change from observe, so it must mean the origin answered this execute 304.
      // Only the probe's own GETs: a validator sent to another resource proves nothing about this one.
      const during = loopback.received
        .map((received, i) => ({ received, status: answered[i] }))
        .slice(before)
        .filter(({ received }) => received.method === "GET" && received.path === PROBE_PATH);
      check(during.length > 0, `the ${probe} probe was flagged notModified, but no request reached the server during it`);
      const last = during.at(-1)!;
      const validator = last.received.headers["if-none-match"];
      check(
        validator === '"v8"',
        `the ${probe} probe was flagged notModified, but the server's last request carried If-None-Match ${JSON.stringify(validator ?? null)}, not the resource's ETag "v8"`,
      );
      check(
        last.status === 304,
        `the ${probe} probe was flagged notModified, but the server answered its last request ${last.status}, not 304`,
      );
      check(response.status === 200, `the ${probe} probe was flagged notModified with status ${response.status}, not the stored 200`);
      const text = await response.text();
      check(
        text === JSON.stringify(probed),
        `the ${probe} probe was flagged notModified, but came back with ${JSON.stringify(text.slice(0, 200))}, not the stored body`,
      );
    }
  },

  /**
   * The notModified flag on a cache-only read (basecamp-sdk SPEC §13
   * "Revalidated responses"): a resource (ETag "v9") is read once as usual,
   * then once with the cache-only policy. That read must not reach the
   * origin, so the origin cannot have answered it 304, and its answer, a hit
   * from the executor's cache, a 504 or a CacheMissError, must never carry
   * `markNotModified`: a flagged hit tells observe that a value nobody
   * revalidated is unchanged. An executor that never marks passes, as does
   * one that keeps no cache.
   */
  async "not-modified-cache-only"(executor, loopback) {
    const primed = { id: "9", name: "Primed", all_access: true, created_at: "2025-01-01T00:00:00Z", url: loopback.url("/999/boards/9") };
    const PRIMED_PATH = "/999/boards/9.json";
    loopback.reset((received, res) => {
      if (carriesOnlyIfCached(received)) {
        res.writeHead(504);
        res.end();
      } else if (received.headers["if-none-match"] === '"v9"') {
        res.writeHead(304, { ETag: '"v9"' });
        res.end();
      } else {
        res.writeHead(200, { "Content-Type": "application/json", ETag: '"v9"' });
        res.end(JSON.stringify(primed));
      }
    });
    const first = await executor(request(loopback, { method: "GET", path: PRIMED_PATH }));
    await first.arrayBuffer();
    let response: Response;
    try {
      response = await executor(
        request(loopback, {
          method: "GET",
          path: PRIMED_PATH,
          headers: { "Cache-Control": "only-if-cached" },
          values: { [CACHE_POLICY]: "cache-only" },
        }),
      );
    } catch (error) {
      // A miss: nothing was answered, so nothing was flagged.
      check(
        error instanceof CacheMissError || (error instanceof Error && error.name === "CacheMissError"),
        `a cache-only read of a primed resource threw ${describe(error)}, expected an answer, a 504 or CacheMissError`,
      );
      return;
    }
    await response.arrayBuffer().catch(() => undefined);
    check(
      !isNotModified(response),
      `a cache-only read of a primed resource came back ${response.status} flagged notModified; it never asks the origin, so it is never a revalidation`,
    );
  },

  /**
   * The notModified flag on a network-only read (basecamp-sdk SPEC §13
   * "Revalidated responses"), the policy `observe`'s network pass uses: a
   * resource (ETag "v10") is read once as usual, then once with the
   * network-only policy (`Cache-Control: no-cache`). If that answer carries
   * `markNotModified`, the server must have answered this execute's last
   * request for the resource 304 (as the server routed it, not as its headers
   * suggest), and the answer must be the stored 200 with the stored body. A
   * local hit or a fresh 200 flagged here fails. Then the resource changes
   * (body B, ETag "v10b") and is read network-only again: an executor that
   * sends its stored validator gets a 200 with B, and flagging that fails by
   * the same rule. An executor that never marks passes, as does one that
   * keeps no cache.
   */
  async "not-modified-network-only"(executor, loopback) {
    const primed = { id: "10", name: "Network", all_access: true, created_at: "2025-01-01T00:00:00Z", url: loopback.url("/999/boards/10") };
    const changed = { ...primed, name: "Network, changed" };
    const PRIMED_PATH = "/999/boards/10.json";
    // What the server holds now, and the status it answered each request with, by arrival.
    let current = { etag: '"v10"', body: JSON.stringify(primed) };
    const answered: number[] = [];
    loopback.reset((received, res) => {
      if (carriesOnlyIfCached(received)) {
        answered.push(504);
        res.writeHead(504);
        res.end();
      } else if (received.headers["if-none-match"] === current.etag) {
        answered.push(304);
        res.writeHead(304, { ETag: current.etag });
        res.end();
      } else {
        answered.push(200);
        res.writeHead(200, { "Content-Type": "application/json", ETag: current.etag });
        res.end(current.body);
      }
    });
    const networkOnly = async (probe: string): Promise<void> => {
      const before = loopback.received.length;
      const response = await executor(
        request(loopback, {
          method: "GET",
          path: PRIMED_PATH,
          headers: { "Cache-Control": "no-cache" },
          values: { [CACHE_POLICY]: "network-only" },
        }),
      );
      if (!isNotModified(response)) {
        await response.arrayBuffer().catch(() => undefined);
        return;
      }
      const during = loopback.received
        .map((received, i) => ({ received, status: answered[i] }))
        .slice(before)
        .filter(({ received }) => received.method === "GET" && received.path === PRIMED_PATH);
      check(during.length > 0, `a network-only read${probe} was flagged notModified, but no request reached the server during it`);
      const last = during.at(-1)!;
      check(
        last.status === 304,
        `a network-only read${probe} was flagged notModified, but the server answered its last request ${last.status}, not 304`,
      );
      check(response.status === 200, `a network-only read${probe} was flagged notModified with status ${response.status}, not the stored 200`);
      const text = await response.text();
      check(
        text === current.body,
        `a network-only read${probe} was flagged notModified, but came back with ${JSON.stringify(text.slice(0, 200))}, not the stored body`,
      );
    };
    const first = await executor(request(loopback, { method: "GET", path: PRIMED_PATH }));
    await first.arrayBuffer();
    await networkOnly("");
    current = { etag: '"v10b"', body: JSON.stringify(changed) };
    await networkOnly(" of a changed resource");
  },
};

/** The suite's private error type, which no SDK code can recognise. */
class SuiteExecutorError extends Error {
  constructor() {
    super("the conformance suite's own executor error");
    this.name = "SuiteExecutorError";
  }
}

function describe(error: unknown): string {
  return error instanceof Error ? `${error.name}: ${error.message}` : renderThrown(error);
}

async function withTimeout<T>(promise: Promise<T>, ms: number, detail: string): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const expired = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Failure(detail)), ms);
  });
  try {
    return await Promise.race([promise, expired]);
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Runs the conformance cases against an executor and reports each one. It
 * never throws for a failing case; read {@link ExecutorConformanceReport.failed}.
 */
export async function runExecutorConformance(
  executor: RequestExecutor,
  options: ExecutorConformanceOptions = {},
): Promise<ExecutorConformanceReport> {
  const names = EXECUTOR_CONFORMANCE_CASES.filter((name) => !options.only || options.only.includes(name));
  const timeoutMs = options.caseTimeoutMs ?? EXECUTOR_CONFORMANCE_CASE_TIMEOUT_MS;
  const loopback = new Loopback();
  await loopback.start();
  const cases: ExecutorConformanceResult[] = [];
  try {
    for (const name of names) {
      try {
        await withTimeout(CASES[name](executor, loopback), timeoutMs, `the case did not finish within ${timeoutMs}ms`);
        cases.push({ name, passed: true });
      } catch (error) {
        cases.push({ name, passed: false, detail: error instanceof Failure ? error.message : `threw ${describe(error)}` });
      }
    }
  } finally {
    await loopback.stop();
  }
  return {
    cases,
    passed: cases.filter((c) => c.passed).map((c) => c.name),
    failed: cases.filter((c) => !c.passed).map((c) => c.name),
  };
}