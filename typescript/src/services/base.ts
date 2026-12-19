/**
 * Base service class for Fizzy API services.
 *
 * Provides shared functionality for all service classes including:
 * - Error handling with typed FizzyError
 * - Hooks integration for observability
 * - Automatic pagination via Link headers
 * - Single-page reads (page siblings) over the same Link resolution
 */

import type { FizzyHooks, OperationInfo, OperationResult } from "../hooks.js";
import { FizzyError, errorFromResponse, idempotencyKeyOf, isOutcomeUnknownRefusal } from "../errors.js";
import { ListResult, makePage, parseOptionalTotalCount, type Page, type PaginationOptions } from "../pagination.js";
import { parseNextLink, resolveNextLink, isSameOrigin } from "../pagination-utils.js";
import type { WirePaths } from "../wire-paths.js";
import type createClient from "openapi-fetch";
import {
  isSdkClient,
  needsSdkClient,
  requestCallInit,
  snapshotRequestOptions,
  type RequestCallInit,
  type RequestOptions,
} from "../request-options.js";

/**
 * Raw client type from openapi-fetch, over WirePaths (see wire-paths.ts for why
 * open enums are plain strings at this layer).
 */
export type RawClient = ReturnType<typeof createClient<WirePaths>>;

/**
 * Response type from openapi-fetch methods.
 */
export interface FetchResponse<T> {
  data?: T;
  error?: unknown;
  response: Response;
}

/** Maximum pages to follow as a safety cap against infinite loops. */
export const MAX_PAGES = 10_000;

const CONTINUATION_HINT = "Pass the next string of an earlier Page unchanged.";

/**
 * Names the operation a continuation request continues, in the request's
 * openapi-fetch `params` (which every middleware receives). A continuation's
 * URL need not match any route the retry middleware can map back to an
 * operation, so it reads the operation from here instead of re-inferring it
 * from the URL. A symbol key never reaches the wire.
 */
export const CONTINUED_OPERATION: unique symbol = Symbol("fizzy.continuedOperation");

/**
 * The extra request options a page read hands its first request: the Request
 * constructor openapi-fetch builds the request with, which records the URL
 * the read asked for.
 */
export interface PageRequestInit {
  Request: typeof Request;
}

/**
 * Checks a caller-held page continuation before anything is sent: it must
 * parse as an absolute URL (scheme and host) and be same-origin with the
 * configured base URL, so a tampered or foreign continuation never receives
 * credentials. Every refusal is a `usage` error.
 */
function continuationTarget(continuation: string, configuredBaseUrl: string): URL {
  // No message echoes the continuation: a stored URL may carry a token into
  // logs. The cross-origin refusal names its origin only.
  let url: URL;
  try {
    url = new URL(continuation);
  } catch {
    throw new FizzyError("usage", "Page continuation is not an absolute URL", { hint: CONTINUATION_HINT });
  }
  if (!url.host) {
    throw new FizzyError("usage", "Page continuation has no host", { hint: CONTINUATION_HINT });
  }
  if (!isSameOrigin(url.href, configuredBaseUrl)) {
    throw new FizzyError(
      "usage",
      `Page continuation is not on the configured origin: ${url.protocol}//${url.host}`,
      { hint: "A continuation is only valid on the client that produced it." },
    );
  }
  return url;
}

/** Thrown by the path probe's Request constructor, carrying the URL it was built for. */
class FirstRequestUrl {
  constructor(readonly url: string) {}
}

/**
 * The path of the first request a page sibling's `fn` builds (README
 * "Single-page reads", step 2c), learned by running `fn` itself: openapi-fetch
 * builds the request's URL (base URL, account, path parameters) and constructs
 * the Request before any middleware runs, so a Request constructor that records
 * the URL and throws stops it there. Nothing is sent, and no middleware or hook
 * sees it. The path is the one the real request would carry, as the URL parser
 * reports it, percent-encoding kept.
 */
async function firstRequestPath<T>(fn: (init: PageRequestInit) => Promise<FetchResponse<T>>): Promise<string> {
  const probe: PageRequestInit = {
    Request: class extends Request {
      constructor(...args: ConstructorParameters<typeof Request>) {
        super(...args);
        throw new FirstRequestUrl(this.url);
      }
    },
  };
  try {
    await fn(probe);
  } catch (err) {
    if (err instanceof FirstRequestUrl) return new URL(err.url).pathname;
    throw err;
  }
  throw new FizzyError("api_error", "Page read built no request to check its continuation against");
}

/**
 * A Request constructor for openapi-fetch that records the URL of the request
 * it builds, before any middleware runs. A last resort only: a response that
 * went through a client createFizzyClient built carries the URL its request
 * was actually sent to (redirect.ts answeredFrom), even when a custom
 * transport built it without one. What still arrives with an empty url went
 * through no SDK transport: a service over a bare openapi-fetch client, or a
 * client middleware answering in place of sending. Such a response may have
 * been redirected or moved where the SDK cannot see, so this is the best
 * guess left.
 */
function requestUrlRecorder(): { Request: typeof Request; url: () => string | undefined } {
  let recorded: string | undefined;
  return {
    Request: class extends Request {
      constructor(...args: ConstructorParameters<typeof Request>) {
        super(...args);
        recorded = this.url;
      }

      // openapi-fetch checks what a middleware returns with `instanceof`
      // this constructor; a middleware's plain new Request(...) must pass.
      static override [Symbol.hasInstance](value: unknown): boolean {
        return value instanceof globalThis.Request;
      }
    },
    url: () => recorded,
  };
}

/**
 * Refuses a first-page read that leaves out a query parameter its walk
 * requires (README "Single-page reads", step 1). Only a read with no
 * continuation is checked: a continuation carries its own query.
 */
function requireQueryParams(required: Record<string, unknown>): void {
  for (const [name, value] of Object.entries(required)) {
    if (value === undefined || value === null) {
      throw new FizzyError(
        "usage",
        `Missing required query parameter ${name} for the first page`,
        { hint: "Pass it, or pass the continuation of an earlier page." },
      );
    }
  }
}

/**
 * Abstract base class for all Fizzy API services.
 */
export abstract class BaseService {
  protected readonly client: RawClient;
  protected readonly hooks?: FizzyHooks;

  /**
   * Authenticated fetch for pagination follow-up requests, carrying the
   * call's options. Provided by createFizzyClient; a service constructed
   * directly over `client.raw` uses that client's, and one over a bare
   * openapi-fetch client the global fetch with the call's signal (the only
   * option such a client accepts).
   */
  protected readonly fetchPage: (url: string, requestOptions?: RequestOptions, operation?: OperationInfo) => Promise<Response>;

  /**
   * The client's configured base URL. A page sibling checks a caller-held
   * continuation against its origin before sending it; without one, every
   * continuation is refused.
   */
  protected readonly baseUrl?: string;

  constructor(
    client: RawClient,
    hooks?: FizzyHooks,
    fetchPage?: (url: string, requestOptions?: RequestOptions, operation?: OperationInfo) => Promise<Response>,
    baseUrl?: string,
  ) {
    this.client = client;
    this.hooks = hooks;
    this.fetchPage = fetchPage ?? clientFetchPage(client) ?? bareFetchPage;
    this.baseUrl = baseUrl;
  }

  /**
   * The operation to bind to each request a call makes. A client built on an
   * executor hands it over as `ExecutorRequest.operation`; every client reads
   * it to tell which POSTs carry an `Idempotency-Key` (basecamp-sdk SPEC
   * "Idempotency Wiring"), since a path holding a non-numeric id (a board's)
   * maps to no operation.
   */
  private boundOperation(info: OperationInfo): OperationInfo | undefined {
    return info;
  }

  /**
   * Refuses, as `usage` before any hook fires or anything is sent, a call
   * carrying caller headers, configure or values on a client createFizzyClient
   * did not build: only its client applies headers and configure, so a bare
   * openapi-fetch client would send the call without them (an
   * Idempotency-Key silently dropped), and only its transport path carries
   * values to every request, where a bare client's walk sends its later
   * pages over the global fetch without them (a transport policy changing
   * mid-walk). A signal needs neither, and passes.
   */
  private refuseUnappliedOptions(requestOptions: RequestOptions | undefined): void {
    if (needsSdkClient(requestOptions) && !isSdkClient(this.client)) {
      throw new FizzyError(
        "usage",
        "Request options with headers, configure or values need a client createFizzyClient built; this service's client would send the call, or its later pages, without them",
        { hint: "Construct the service over createFizzyClient(...).raw, or pass only a signal." },
      );
    }
  }

  /**
   * Executes an API request with error handling and hooks integration.
   *
   * @param requestOptions - Per-call request options, carried to every attempt.
   * Refused (`usage`) before any hook fires or anything is sent when a
   * caller header is one the SDK or the transport owns.
   */
  protected async request<T>(
    info: OperationInfo,
    fn: (init?: RequestCallInit) => Promise<FetchResponse<T>>,
    requestOptions?: RequestOptions,
  ): Promise<T> {
    return this.execute(info, fn, requestOptions, false);
  }

  /**
   * An operation whose spec marks a 204 as a success with no result
   * (x-fizzy-no-content-success): undefined on the 204 only. Any other
   * success must carry a body, so an empty 200 is an error, never a missing
   * result.
   */
  protected async requestOrNoContent<T>(
    info: OperationInfo,
    fn: (init?: RequestCallInit) => Promise<FetchResponse<T>>,
    requestOptions?: RequestOptions,
  ): Promise<T | undefined> {
    return this.execute(info, fn, requestOptions, true);
  }

  private async execute<T>(
    info: OperationInfo,
    fn: (init?: RequestCallInit) => Promise<FetchResponse<T>>,
    requestOptions: RequestOptions | undefined,
    bodyRequiredUnless204: boolean,
  ): Promise<T> {
    requestOptions = snapshotRequestOptions(requestOptions);
    this.refuseUnappliedOptions(requestOptions);
    const start = performance.now();
    let result: OperationResult = { durationMs: 0 };

    try { this.hooks?.onOperationStart?.(info); } catch { /* hooks must not interrupt */ }

    try {
      const { data, error, response } = await fn(requestCallInit(requestOptions, this.boundOperation(info)));
      result.durationMs = Math.round(performance.now() - start);

      if (!response.ok || error) {
        const fizzyError = await this.handleError(response, error);
        result.error = fizzyError;
        throw fizzyError;
      }

      if (response.status === 204) {
        return undefined as T;
      }
      if (data === undefined) {
        if (bodyRequiredUnless204) {
          throw new FizzyError("api_error", `${info.operation} answered ${response.status} with no body`);
        }
        return undefined as T;
      }

      return data;
    } catch (err) {
      result.durationMs = Math.round(performance.now() - start);
      if (err instanceof Error) {
        result.error = err;
      }
      throw err;
    } finally {
      try { this.hooks?.onOperationEnd?.(info, result); } catch { /* hooks must not interrupt */ }
    }
  }

  /**
   * Executes a paginated API request, automatically following Link headers.
   * Returns a ListResult<T> which extends Array<T>.
   * Fizzy does not emit X-Total-Count.
   */
  protected async requestPaginated<T>(
    info: OperationInfo,
    fn: (init?: RequestCallInit & PageRequestInit) => Promise<FetchResponse<T[]>>,
    paginationOpts?: PaginationOptions,
    requestOptions?: RequestOptions,
  ): Promise<ListResult<T>> {
    requestOptions = snapshotRequestOptions(requestOptions);
    this.refuseUnappliedOptions(requestOptions);
    // The URL the first page was built for: the last resort for a response
    // with no url (see requestUrlRecorder).
    const firstRequest = requestUrlRecorder();
    const start = performance.now();
    let result: OperationResult = { durationMs: 0 };

    try { this.hooks?.onOperationStart?.(info); } catch { /* hooks must not interrupt */ }

    try {
      const { data, error, response } = await fn({ ...requestCallInit(requestOptions, this.boundOperation(info)), Request: firstRequest.Request });
      result.durationMs = Math.round(performance.now() - start);

      if (!response.ok || error) {
        const fizzyError = await this.handleError(response, error);
        result.error = fizzyError;
        throw fizzyError;
      }

      const firstPageItems: T[] = data ?? [];
      const maxItems = paginationOpts?.maxItems;

      if (maxItems && maxItems > 0 && firstPageItems.length >= maxItems) {
        const hasMore = firstPageItems.length > maxItems
          || parseNextLink(response.headers.get("Link")) !== null;
        result.durationMs = Math.round(performance.now() - start);
        return new ListResult(firstPageItems.slice(0, maxItems), { truncated: hasMore });
      }

      const { items: allItems, truncated } = await this.followPagination(
        response,
        firstRequest.url(),
        firstPageItems,
        maxItems,
        requestOptions,
        this.boundOperation(info),
      );

      result.durationMs = Math.round(performance.now() - start);
      return new ListResult(allItems, { truncated });
    } catch (err) {
      result.durationMs = Math.round(performance.now() - start);
      if (err instanceof Error) {
        result.error = err;
      }
      throw err;
    } finally {
      try { this.hooks?.onOperationEnd?.(info, result); } catch { /* hooks must not interrupt */ }
    }
  }

  /**
   * Reads ONE page of a Link-paginated operation: exactly one request, no
   * Link following.
   *
   * Without a continuation (absent or empty), `fn` is sent — the same first
   * request the walking method builds — once `required` (the walk's required
   * query parameters, by wire name) all have values. With one, `required` is
   * ignored and the continuation is checked (absolute, on the configured
   * origin, and on the path `fn` builds from this call's path parameters;
   * `usage` otherwise, before anything is sent or any hook runs) and a GET to
   * it goes through the same client, so
   * the same auth, middleware, retry policy and error mapping apply, and the
   * hooks see `info`, which names the walking operation. A service with no
   * configured base URL has no origin to check the issued next against, so
   * every page read on it is a `usage` error before anything is sent.
   */
  protected async requestPage<T>(
    info: OperationInfo,
    fn: (init: PageRequestInit & RequestCallInit) => Promise<FetchResponse<T[]>>,
    continuation?: string,
    required?: Record<string, unknown>,
    requestOptions?: RequestOptions,
  ): Promise<Page<T>> {
    requestOptions = snapshotRequestOptions(requestOptions);
    this.refuseUnappliedOptions(requestOptions);
    if (!this.baseUrl) {
      // The issued next is checked against the configured origin; without one
      // there is nothing to check it against.
      throw new FizzyError(
        "usage",
        "Cannot read a page: this service has no configured base URL to check page links against",
        { hint: "Use a service from createFizzyClient(), or pass baseUrl when constructing it." },
      );
    }
    const target = continuation ? continuationTarget(continuation, this.baseUrl) : undefined;
    if (target) {
      // Step 2c: the continuation must name the path this call's own path
      // parameters build, so one saved for another list, operation or account
      // is refused rather than read as this call's page. The message names
      // only this call's path, never the continuation's.
      const expected = await firstRequestPath(fn);
      if (target.pathname !== expected) {
        throw new FizzyError(
          "usage",
          `Page continuation is not on this call's path ${expected}`,
          { hint: "Pass a continuation back with the same path parameters that produced it." },
        );
      }
    } else if (required) {
      requireQueryParams(required);
    }
    // The URL the request was built for: the last resort for a response with
    // no url (see requestUrlRecorder).
    const requested = requestUrlRecorder();
    const init: PageRequestInit & RequestCallInit = {
      ...requestCallInit(requestOptions, this.boundOperation(info)),
      Request: requested.Request,
    };
    const send = target
      ? () => this.getContinuation<T[]>(target, info.operation, init)
      : () => fn(init);

    const start = performance.now();
    let result: OperationResult = { durationMs: 0 };

    try { this.hooks?.onOperationStart?.(info); } catch { /* hooks must not interrupt */ }

    try {
      const { data, error, response } = await send();
      result.durationMs = Math.round(performance.now() - start);

      if (!response.ok || error) {
        const fizzyError = await this.handleError(response, error);
        result.error = fizzyError;
        throw fizzyError;
      }

      // A relative next link resolves against the URL the response answered,
      // which the SDK's transport boundary gives a response built without
      // one; only a response no SDK transport saw falls back.
      const answeredUrl = response.url || requested.url() || target?.href || "";
      // The next link must stay on the request's origin, which for every page
      // read is the configured base URL's (a continuation is checked against
      // it above). Never the answered URL: fetch follows redirects, so a
      // request redirected off-origin would otherwise vouch for an off-origin
      // Link.
      const link = resolveNextLink(response.headers.get("Link"), answeredUrl, this.baseUrl);
      if (link && !link.sameOrigin) {
        throw new FizzyError(
          "api_error",
          `Pagination Link header points to different origin: ${link.url}`,
        );
      }

      return makePage(data ?? [], link?.url ?? null, parseOptionalTotalCount(response));
    } catch (err) {
      result.durationMs = Math.round(performance.now() - start);
      if (err instanceof Error) {
        result.error = err;
      }
      throw err;
    } finally {
      try { this.hooks?.onOperationEnd?.(info, result); } catch { /* hooks must not interrupt */ }
    }
  }

  /**
   * GETs a validated continuation through the operation's ordinary client, so
   * every middleware (auth, hooks, cache, retry) sees the continuation itself.
   * openapi-fetch appends the path to the per-request `baseUrl` verbatim when
   * no path or query params are given, so origin + path + query is exactly the
   * continuation. The params carry only the continued operation's name
   * (CONTINUED_OPERATION), so the retry policy is that operation's.
   */
  private getContinuation<D>(target: URL, operation: string, init: PageRequestInit & RequestCallInit): Promise<FetchResponse<D>> {
    const get = this.client.GET as unknown as (
      path: string,
      init: PageRequestInit & RequestCallInit & { baseUrl: string; params: { [CONTINUED_OPERATION]: string } },
    ) => Promise<FetchResponse<D>>;
    return get(`${target.pathname}${target.search}`, {
      ...init,
      baseUrl: target.origin,
      params: { [CONTINUED_OPERATION]: operation },
    });
  }

  private async followPagination<T>(
    initialResponse: Response,
    firstRequestedUrl: string | undefined,
    firstPageItems: T[],
    maxItems: number | undefined,
    requestOptions: RequestOptions | undefined,
    operation: OperationInfo | undefined,
  ): Promise<{ items: T[]; truncated: boolean }> {
    const allItems = [...firstPageItems];
    let response = initialResponse;
    // The URL the current page was requested at. A relative next link resolves
    // against the URL the response answered (which the SDK's transport
    // boundary gives a response built without one), and against this only
    // when no SDK transport saw the response, as a page read does.
    let requestedUrl = firstRequestedUrl ?? "";
    // Links are checked against the configured origin: fetch follows
    // redirects, so the first page's answered URL can be foreign and must not
    // vouch for a foreign Link. Only a service with no base URL falls back to
    // it, or to the URL the first page was requested at.
    const origin = this.baseUrl ?? (initialResponse.url || requestedUrl);

    for (let page = 1; page < MAX_PAGES; page++) {
      // A next link off that origin is not followed: the walk stops there,
      // reporting the list as truncated.
      const link = resolveNextLink(response.headers.get("Link"), response.url || requestedUrl, origin);
      if (!link || !link.sameOrigin) break;
      requestedUrl = link.url;

      // Each page carries the call's options, and on an executor client its
      // operation (an option-less call on the default stack passes neither,
      // so a fetchPage of one argument is still called as it always was).
      response = requestOptions || operation
        ? await this.fetchPage(link.url, requestOptions, operation)
        : await this.fetchPage(link.url);

      if (!response.ok) {
        throw await errorFromResponse(response, response.headers.get("X-Request-Id") ?? undefined);
      }

      const pageItems: T[] = (await response.json()) as T[];
      allItems.push(...pageItems);

      if (maxItems && maxItems > 0 && allItems.length >= maxItems) {
        return { items: allItems.slice(0, maxItems), truncated: true };
      }
    }

    const hasMore = parseNextLink(response.headers.get("Link")) !== null;
    return { items: allItems, truncated: hasMore };
  }

  protected async handleError(response: Response, error?: unknown): Promise<FizzyError> {
    if (error instanceof FizzyError) {
      return error;
    }
    const requestId = response.headers.get("X-Request-Id") ?? undefined;
    // openapi-fetch has already read an error's body into `error`. A 422's
    // message is built from that body, so hand it over; other statuses keep
    // the message they have always had. So does a keyed create's refusal
    // (basecamp-sdk SPEC §13 "Refusals"), which is told apart by the body's
    // `code` and can come only from a server that honours keys.
    const refusal = idempotencyKeyOf(response) !== undefined && isOutcomeUnknownRefusal(response.status, error);
    const readBody = (response.status === 422 || refusal) && response.bodyUsed ? error : undefined;
    return errorFromResponse(response, requestId, readBody);
  }
}

type FetchPage = (url: string, requestOptions?: RequestOptions, operation?: OperationInfo) => Promise<Response>;

/**
 * The follow-up page fetch of the client `client` belongs to, for a service
 * constructed directly over `client.raw` (the same object createFizzyClient
 * returns): its auth, its configured transport, and the call's full options
 * (headers, configure, values, signal) on every page, exactly as on a
 * service the client built.
 */
function clientFetchPage(client: RawClient): FetchPage | undefined {
  const fetchPage = (client as unknown as { __fetchPage?: unknown }).__fetchPage;
  return typeof fetchPage === "function" ? (fetchPage as FetchPage) : undefined;
}

/**
 * The follow-up page fetch of a service over a bare openapi-fetch client (not
 * one createFizzyClient built), which has no credential, transport or
 * request-options path to lend: the global fetch, with the call's signal.
 * A call carrying caller headers, configure or values is refused before it
 * starts on such a client (BaseService.refuseUnappliedOptions), so only a
 * signal reaches here.
 */
function bareFetchPage(url: string, requestOptions?: RequestOptions): Promise<Response> {
  return fetch(url, { headers: { Accept: "application/json" }, signal: requestOptions?.signal });
}
