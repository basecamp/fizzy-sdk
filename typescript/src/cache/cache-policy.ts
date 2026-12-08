/**
 * Cache policy (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads").
 *
 * The policy is a per-call request option under the SDK's own key, the only
 * key in `values` the SDK reads. Without its ETag cache (`enableCache`) this
 * client has no response store, so it acts on the policy in HTTP's terms
 * only: on a GET whose policy is cache-only or network-only it sets
 * `Cache-Control: only-if-cached` or `no-cache` before the caller's headers
 * (so a caller `Cache-Control` replaces it), and the key still reaches the
 * transport or executor with the rest of the options. With the ETag cache on,
 * a cache-only GET is answered from the store, or is `cache_miss`, with no
 * send (basecamp-sdk SPEC §17), and a network emission's `notModified` reports
 * whether the store answered every request with a 304. Under an app executor
 * the executor says so instead, with `markNotModified` (basecamp-sdk SPEC §13
 * "Revalidated responses").
 */

import { snapshotRequestOptions, withCachePolicyValue, withSignal, type RequestOptions } from "../request-options.js";
import type { Middleware } from "openapi-fetch";
import type { Page } from "../pagination.js";

/**
 * The request-options key the SDK reads (the only one in `values` it reads).
 *
 * @example
 * ```ts
 * await client.boards.list(undefined, { values: { [CACHE_POLICY]: "cache-only" } });
 * ```
 */
export const CACHE_POLICY: unique symbol = Symbol.for("@37signals/fizzy.cachePolicy");

/**
 * Per-call cache policy, with the meaning of the matching RFC 9111 request
 * directive: `"default"` revalidates (no directive), `"cache-only"` is
 * `only-if-cached`, `"network-only"` is `no-cache` (go to the origin;
 * validators are allowed and a 304 confirms what is stored; store the
 * answer). Anything else under the key is treated as `"default"`. The policy
 * applies to GETs only: on any other method no directive is sent, and an
 * executor receives the policy as `"default"`.
 */
export type CachePolicy = "default" | "cache-only" | "network-only";

/** One emission of `client.observe`. */
export interface Observed<T> {
  value: T;
  source: "cache" | "network";
  /**
   * Network emissions only: every request of the read (each page of a walk)
   * was answered 304 and served from the SDK's ETag store (`enableCache`),
   * or, on a client built with an app executor, came back 2xx marked with
   * `markNotModified`. Each GET revalidated what the store held when it was
   * sent, so `value` is what was stored then: usually the cache emission's
   * value, but another read through the same store can refresh it between
   * the passes. Skip a redraw on it only when this stream rendered its cache
   * emission and nothing else wrote the store meanwhile; when unsure, render.
   * False for a read that sent nothing, and always false with neither a
   * store nor an executor.
   */
  notModified: boolean;
}

/**
 * One network pass of `observe` or `observePages`: each GET call it made,
 * keyed by the call's first attempt, with whether the answer it finally got
 * was a revalidation; and the signal an app executor is handed in its place.
 */
interface Pass {
  answers: Map<object, boolean>;
  untallied: AbortSignal;
}

/**
 * The passes, keyed on each pass's own AbortSignal, which every copy of the
 * options a read makes (composites spread them) carries unchanged, so nothing
 * is added to the options a caller or executor sees.
 */
const passes = new WeakMap<AbortSignal, Pass>();

/** A retry attempt's first attempt: one call, however many attempts it took. */
const firstAttempts = new WeakMap<Request, Request>();

/**
 * Records that `retry` is another attempt of the call `attempt` belongs to,
 * so a pass counts the answer that call finally got, as basecamp-sdk's store
 * does (it settles a call once, after its retries).
 */
export function continuesCall(retry: Request, attempt: Request): void {
  firstAttempts.set(retry, firstAttempts.get(attempt) ?? attempt);
}

/**
 * Records one GET attempt's answer (or its failure, as `false`) toward the
 * network pass its options belong to, replacing any earlier attempt's answer
 * for the same call; outside a pass, nothing. `notModified` is true only for
 * a 304 the SDK's store answered, or an app executor's 2xx marked with
 * `markNotModified`. Every GET the SDK sends or answers locally is recorded,
 * with a store or without one, so a pass can't miss one.
 */
export function noteRevalidation(options: RequestOptions | undefined, request: Request, notModified: boolean): void {
  const pass = options?.signal ? passes.get(options.signal) : undefined;
  pass?.answers.set(firstAttempts.get(request) ?? request, notModified);
}

/**
 * Each GET call's own token, on the request its last middleware handed on
 * (a retry finds its first attempt's, through continuesCall).
 */
const callTokens = new WeakMap<Request, object>();

/** The call each answer was handed back for, by its token, and whether it was a revalidation. */
const answeredFor = new WeakMap<Response, { token: object; revalidated: boolean }>();

/**
 * Marks `response` as the answer the recording point (the ETag store's send,
 * or an app executor's execute) handed back for `request`'s call, with
 * whether it was a revalidation, and returns it.
 */
export function recordedAnswer(request: Request, response: Response, revalidated: boolean): Response {
  const token = callTokens.get(firstAttempts.get(request) ?? request);
  if (token) answeredFor.set(response, { token, revalidated });
  return response;
}

/**
 * One GET made through the client's request methods during the network pass
 * its signal keys (undefined outside a pass): `middleware`, appended last to
 * the call's own, gives the request it hands on this call's token, and
 * `settle` counts the call, as a revalidation only when the answer the
 * caller got is the one the recording point handed back for this very call
 * and recorded as one. A
 * `client.use()` middleware can answer a GET in place of sending it, which
 * skips the fetch the recording point sits in (and every `onResponse`), or
 * replace the answer on its way back, with a new response or one handed back
 * for another call; either way the pass never saw what the caller got. The
 * verdict is the call's own, keyed on its token, whatever request objects
 * its middleware handed on and whatever options they carry.
 */
export function talliedGet(signal: AbortSignal | undefined): { middleware: Middleware; settle(response: Response | undefined): void } | undefined {
  const pass = signal ? passes.get(signal) : undefined;
  if (!pass) return undefined;
  const token = {};
  return {
    middleware: {
      onRequest({ request }) {
        callTokens.set(request, token);
        return undefined;
      },
    },
    settle(response) {
      const answer = response ? answeredFor.get(response) : undefined;
      pass.answers.set(token, answer?.token === token && answer.revalidated);
    },
  };
}

/**
 * The signal an app executor's `execute` is handed during a network pass:
 * the pass's one untallied signal, which aborts with the pass's own but keys
 * no tally. An executor that hands it, or the options carrying it, to another
 * SDK client would otherwise have that client's GETs counted toward this
 * pass; what the pass counts is the response the executor returns. Outside a
 * pass, the signal itself.
 */
export function untalliedSignal(signal: AbortSignal | undefined): AbortSignal | undefined {
  return (signal && passes.get(signal)?.untallied) ?? signal;
}

/**
 * A new signal that aborts when `signal` does, with its reason, and the
 * function that detaches it (AbortSignal.any needs Node 20.3, and holds no
 * handle to detach).
 */
function follow(signal: AbortSignal): { signal: AbortSignal; detach: () => void } {
  const controller = new AbortController();
  if (signal.aborted) {
    controller.abort(signal.reason);
    return { signal: controller.signal, detach: () => {} };
  }
  const onAbort = (): void => controller.abort(signal.reason);
  signal.addEventListener("abort", onAbort, { once: true });
  return { signal: controller.signal, detach: () => signal.removeEventListener("abort", onAbort) };
}

/** The policy a call's options carry; anything unrecognised is the default. */
export function policyOf(options: RequestOptions | undefined): CachePolicy {
  const value = options?.values?.[CACHE_POLICY];
  return value === "cache-only" || value === "network-only" ? value : "default";
}

/** The RFC 9111 request directive a policy stands for, if any. */
export function directive(policy: CachePolicy): string | undefined {
  return policy === "cache-only" ? "only-if-cached" : policy === "network-only" ? "no-cache" : undefined;
}

/**
 * Sets the policy's `Cache-Control` on a GET (basecamp-sdk SPEC §13 "No SDK
 * store"). Called before the caller's headers are applied, so a caller
 * `Cache-Control` wins.
 */
export function applyCachePolicyHeader(request: Request, options: RequestOptions | undefined): void {
  if (request.method.toUpperCase() !== "GET") return;
  const value = directive(policyOf(options));
  if (value) request.headers.set("Cache-Control", value);
}

/**
 * The internal signal of one observe stream: the caller's (if any) joined
 * with the stream's own controller, which `return()` aborts. `release`
 * detaches it from the caller's signal once the stream has ended.
 */
function streamSignal(callerSignal: AbortSignal | undefined): { signal: AbortSignal; controller: AbortController; release: () => void } {
  const controller = new AbortController();
  const signal = controller.signal;
  if (!callerSignal) return { signal, controller, release: () => {} };
  if (callerSignal.aborted) {
    controller.abort(callerSignal.reason);
    return { signal, controller, release: () => {} };
  }
  // Detached, never aborted, once the stream ends: a signal handed to a
  // request that completed must not report a cancellation afterwards.
  const onAbort = (): void => controller.abort(callerSignal.reason);
  callerSignal.addEventListener("abort", onAbort, { once: true });
  return { signal, controller, release: () => callerSignal.removeEventListener("abort", onAbort) };
}

/** A pass's options: the caller's snapshot with the policy replaced and the pass's signal. */
function passOptions(options: RequestOptions | undefined, policy: CachePolicy, signal: AbortSignal): RequestOptions {
  return withSignal(withCachePolicyValue(options ?? {}, CACHE_POLICY, policy), signal);
}

/**
 * Runs `body` as one network pass under `signal`: on a signal of its own, so
 * its tally counts its requests alone, and hands it whether every GET it
 * made was a revalidation. Once `body` settles, the pass's signals are
 * detached from the stream's, so a caller holding the pass's options keeps
 * no listener alive for each request it made.
 */
async function networkPass<T>(signal: AbortSignal, body: (passSignal: AbortSignal, notModified: () => boolean) => Promise<T>): Promise<T> {
  const pass = follow(signal);
  const untallied = follow(pass.signal);
  const answers = new Map<Request, boolean>();
  passes.set(pass.signal, { answers, untallied: untallied.signal });
  const notModified = (): boolean => answers.size > 0 && [...answers.values()].every(Boolean);
  try {
    return await body(pass.signal, notModified);
  } finally {
    // Nothing is recorded once the pass has its answer, and a caller holding
    // the pass's options must not keep every request it made alive.
    passes.delete(pass.signal);
    untallied.detach();
    pass.detach();
  }
}

/** The two passes of a reactive read, each given the caller's snapshot and the stream's signal. */
interface Passes<E> {
  /** An emission, or undefined for none; throws only when the stream's signal aborted. */
  cache(options: RequestOptions | undefined, signal: AbortSignal): Promise<E | undefined>;
  network(options: RequestOptions | undefined, signal: AbortSignal): Promise<E>;
}

/**
 * The stream both reactive reads share (basecamp-sdk SPEC §13 "Reactive
 * reads"). Pulls run one at a time, in order: a `next()` made while another
 * is pending waits for it, so the cache emission always comes first.
 * `return()` doesn't wait: it aborts what is in flight at once. A caller's
 * abort ends the stream with the cancellation even when a read settles
 * successfully as it lands: nothing is emitted after it, and nothing more is
 * read.
 */
function reactiveStream<E>(rawOptions: RequestOptions | undefined, hasCache: boolean, run: Passes<E>): AsyncIterable<E> {
  // One frozen snapshot of the caller's options, taken now: both passes read
  // it, never the caller's object. Options it refuses fail the stream's
  // first step, before anything is read.
  let options: RequestOptions | undefined;
  let refused: unknown;
  try {
    options = snapshotRequestOptions(rawOptions);
  } catch (error) {
    refused = error;
  }
  return {
    [Symbol.asyncIterator](): AsyncIterator<E> {
      const { signal, controller, release } = streamSignal(options?.signal);
      let phase: "cache" | "network" | "done" = hasCache ? "cache" : "network";
      const done = (): IteratorResult<E> => ({ done: true, value: undefined });
      let returned = false;

      const step = async (): Promise<IteratorResult<E>> => {
        if (refused !== undefined && phase !== "done") {
          phase = "done";
          release();
          throw refused;
        }
        if (phase === "cache") {
          phase = "network";
          try {
            signal.throwIfAborted();
            const emission = await run.cache(options, signal);
            signal.throwIfAborted();
            if (emission !== undefined) return { done: false, value: emission };
          } catch (error) {
            if (returned) return done();
            // The caller cancelled: the stream ends with the cancellation,
            // and no network pass starts.
            phase = "done";
            release();
            throw error;
          }
        }
        if (phase === "network") {
          phase = "done";
          try {
            signal.throwIfAborted();
            const emission = await run.network(options, signal);
            // An answer that lands after return() or the caller's abort is
            // not emitted.
            if (returned) return done();
            signal.throwIfAborted();
            return { done: false, value: emission };
          } finally {
            release();
          }
        }
        return done();
      };

      let queue: Promise<unknown> = Promise.resolve();
      return {
        next(): Promise<IteratorResult<E>> {
          const result = queue.then(step);
          queue = result.catch(() => undefined);
          return result;
        },
        async return(): Promise<IteratorResult<E>> {
          returned = true;
          phase = "done";
          controller.abort();
          release();
          return done();
        },
      };
    },
  };
}

/**
 * Cached-then-fresh over any read that passes the options it is handed to
 * every call it makes (basecamp-sdk SPEC §13 "Reactive reads").
 *
 * The cache pass runs only when `hasCache` (a client built with an app
 * executor, whose cache is the executor's to say, or with the SDK's ETag
 * cache on): one read with the cache-only policy, which emits on success and
 * emits nothing on any error (`cache_miss` included), unless the caller
 * cancelled, which ends the stream. The network pass always runs, with the
 * network-only policy; its error ends the stream after any cache emission.
 * Leaving a `for await` early (or calling `return()`) aborts the request in
 * flight.
 */
export function observe<T>(
  read: (options: RequestOptions) => Promise<T>,
  options: RequestOptions | undefined,
  hasCache: boolean,
): AsyncIterable<Observed<T>> {
  return reactiveStream<Observed<T>>(options, hasCache, {
    async cache(snapshot, signal) {
      try {
        return { value: await read(passOptions(snapshot, "cache-only", signal)), source: "cache", notModified: false };
      } catch (error) {
        // Nothing stored, or nothing usable: no cache emission.
        if (signal.aborted) throw error;
        return undefined;
      }
    },
    network: (snapshot, signal) =>
      networkPass(signal, async (passSignal, notModified) => {
        const value = await read(passOptions(snapshot, "network-only", passSignal));
        return { value, source: "network", notModified: notModified() };
      }),
  });
}

/** One emission of `client.observePages`. */
export interface ObservedPages<T> {
  /** The pages read, in order from the first. */
  pages: readonly Page<T>[];
  source: "cache" | "network";
  /**
   * Whether `pages` is the whole list: its last page has no `next`. Always
   * true on a network emission, unless the walk stopped at the client's page
   * cap with a next page still linked.
   */
  complete: boolean;
  /**
   * Network emissions only, by {@link Observed.notModified}'s rule: every
   * page's request was a revalidation of what the store held when it was
   * sent, which another read may have refreshed since the cache emission
   * (the same redraw rule applies). Always false on a cache emission.
   */
  notModified: boolean;
}

/**
 * Cached-then-fresh over a whole paginated list, a page at a time
 * (basecamp-sdk SPEC §13 "Reactive reads", observePages): `readPage` is a
 * page sibling closure, `(continuation, options) => client.boards.listPage({ continuation }, options)`.
 *
 * The cache pass runs only when `hasCache`: the first page with the
 * cache-only policy, then each next page from its continuation, stopping at
 * the first error (`cache_miss` included). If any page hit, it emits those
 * pages with `source: "cache"` and `complete` saying whether the last hit
 * had no `next`; so a miss on page 2 keeps page 1. The network pass walks
 * from the first page with the network-only policy and emits every page; its
 * error ends the stream after any cache emission. Each pass reads at most
 * `maxPages` pages, so a stored or served cycle of links cannot run forever.
 * Leaving a `for await` early (or calling `return()`) aborts the read in
 * flight; after the caller's abort no further page is read.
 */
export function observePages<T>(
  readPage: (continuation: string | undefined, options: RequestOptions) => Promise<Page<T>>,
  options: RequestOptions | undefined,
  hasCache: boolean,
  maxPages: number,
): AsyncIterable<ObservedPages<T>> {
  return reactiveStream<ObservedPages<T>>(options, hasCache, {
    async cache(snapshot, signal) {
      const hits: Page<T>[] = [];
      const cacheOnly = passOptions(snapshot, "cache-only", signal);
      try {
        let continuation: string | undefined;
        do {
          const page = await readPage(continuation, cacheOnly);
          // Cancelled meanwhile: no further page; the stream decides the rest.
          if (signal.aborted) break;
          hits.push(page);
          continuation = page.next ?? undefined;
        } while (continuation && hits.length < maxPages);
      } catch (error) {
        if (signal.aborted) throw error;
        // A miss or an unusable entry: the cached prefix stands.
      }
      if (hits.length === 0) return undefined;
      const last = hits[hits.length - 1]!;
      return { pages: hits, source: "cache", complete: last.next === null, notModified: false };
    },
    network: (snapshot, signal) =>
      networkPass(signal, async (passSignal, notModified) => {
        const pages: Page<T>[] = [];
        const networkOnly = passOptions(snapshot, "network-only", passSignal);
        let continuation: string | undefined;
        do {
          const page = await readPage(continuation, networkOnly);
          // Cancelled meanwhile: no further page; the stream decides the rest.
          if (signal.aborted) break;
          pages.push(page);
          continuation = page.next ?? undefined;
        } while (continuation && pages.length < maxPages);
        return { pages, source: "network", complete: continuation === undefined, notModified: notModified() };
      }),
  });
}
