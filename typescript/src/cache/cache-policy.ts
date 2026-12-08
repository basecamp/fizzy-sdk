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

import { eitherAborts, snapshotRequestOptions, withCachePolicyValue, withSignal, type RequestOptions } from "../request-options.js";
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
   * `markNotModified`, so `value` equals what is stored. False for a read
   * that sent nothing, and always false with neither a store nor an executor.
   */
  notModified: boolean;
}

/** How many GETs a network pass settled, and how many of them were revalidations. */
interface Tally {
  settled: number;
  revalidated: number;
}

/**
 * Per network pass of `observe` and `observePages`: how many GETs the SDK's
 * store settled (or an app executor answered), and how many were a 304 the
 * store answered (or a response the executor marked revalidated). Keyed on
 * the pass's own AbortSignal, which every copy of the options a read makes
 * (composites spread them) carries unchanged, so nothing is added to the
 * options a caller or executor sees.
 */
const revalidations = new WeakMap<AbortSignal, Tally>();

/** The tally each counted response went into, so a retry can take its attempt back out. */
const counted = new WeakMap<Response, { tally: Tally; notModified: boolean }>();

/**
 * Records that the SDK's store settled one GET of a read, and whether it
 * answered a 304; or that an app executor answered one, and whether it marked
 * the answer revalidated. Outside a network pass, nothing. `response`, when
 * given, is the answer counted, which {@link retractRevalidation} can withdraw.
 */
export function noteRevalidation(options: RequestOptions | undefined, notModified: boolean, response?: Response): void {
  const tally = options?.signal ? revalidations.get(options.signal) : undefined;
  if (!tally) return;
  tally.settled++;
  if (notModified) tally.revalidated++;
  if (response) counted.set(response, { tally, notModified });
}

/**
 * Withdraws the count of an attempt the retry middleware is about to replace
 * with another, so a pass counts the answer each GET finally got, as
 * basecamp-sdk's store does (it settles a call once, after its retries).
 */
export function retractRevalidation(response: Response): void {
  const entry = counted.get(response);
  if (!entry) return;
  counted.delete(response);
  entry.tally.settled--;
  if (entry.notModified) entry.tally.revalidated--;
}

/**
 * The signal an app executor's `execute` is handed during a network pass: one
 * that aborts with the pass's own, but keys no tally. An executor that hands
 * it, or the options carrying it, to another SDK client would otherwise have
 * that client's GETs counted toward this pass; what the pass counts is the
 * response the executor returns. Outside a pass, the signal itself.
 */
export function untalliedSignal(signal: AbortSignal | undefined): AbortSignal | undefined {
  return signal && revalidations.has(signal) ? follow(signal) : signal;
}

/** A new signal that aborts when `signal` does, with its reason (AbortSignal.any needs Node 20.3). */
function follow(signal: AbortSignal): AbortSignal {
  return eitherAborts(signal, new AbortController().signal);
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

/** A network pass's signal and tally: its own signal, so the tally counts its requests alone. */
function networkPass(signal: AbortSignal): { signal: AbortSignal; notModified: () => boolean } {
  const passSignal = follow(signal);
  const tally: Tally = { settled: 0, revalidated: 0 };
  revalidations.set(passSignal, tally);
  return { signal: passSignal, notModified: () => tally.settled > 0 && tally.revalidated === tally.settled };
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
  // One frozen snapshot of the caller's options, taken now: both passes read
  // it, never the caller's object. Options it refuses fail the stream's
  // first step, before anything is read.
  let refused: unknown;
  try {
    options = snapshotRequestOptions(options);
  } catch (error) {
    refused = error;
  }
  return {
    [Symbol.asyncIterator](): AsyncIterator<Observed<T>> {
      const { signal, controller, release } = streamSignal(options?.signal);
      let phase: "cache" | "network" | "done" = hasCache ? "cache" : "network";
      const done = (): IteratorResult<Observed<T>> => ({ done: true, value: undefined });
      let returned = false;

      return {
        async next(): Promise<IteratorResult<Observed<T>>> {
          if (refused !== undefined && phase !== "done") {
            phase = "done";
            release();
            throw refused;
          }
          if (phase === "cache") {
            phase = "network";
            try {
              const value = await read(passOptions(options, "cache-only", signal));
              if (returned) return done();
              return { done: false, value: { value, source: "cache", notModified: false } };
            } catch (error) {
              if (returned) return done();
              // The caller cancelled: the stream ends with the cancellation,
              // and no network pass starts.
              if (options?.signal?.aborted) {
                phase = "done";
                release();
                throw error;
              }
              // Nothing stored, or nothing usable: no cache emission.
            }
          }
          if (phase === "network") {
            phase = "done";
            const pass = networkPass(signal);
            try {
              const value = await read(passOptions(options, "network-only", pass.signal));
              // An answer that lands after return() is not emitted.
              if (returned) return done();
              return { done: false, value: { value, source: "network", notModified: pass.notModified() } };
            } finally {
              release();
            }
          }
          return done();
        },
        async return(): Promise<IteratorResult<Observed<T>>> {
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
   * page's request was a revalidation, so `pages` equal what is stored.
   * Always false on a cache emission.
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
 * flight.
 */
export function observePages<T>(
  readPage: (continuation: string | undefined, options: RequestOptions) => Promise<Page<T>>,
  options: RequestOptions | undefined,
  hasCache: boolean,
  maxPages: number,
): AsyncIterable<ObservedPages<T>> {
  let refused: unknown;
  try {
    options = snapshotRequestOptions(options);
  } catch (error) {
    refused = error;
  }
  return {
    [Symbol.asyncIterator](): AsyncIterator<ObservedPages<T>> {
      const { signal, controller, release } = streamSignal(options?.signal);
      let phase: "cache" | "network" | "done" = hasCache ? "cache" : "network";
      const done = (): IteratorResult<ObservedPages<T>> => ({ done: true, value: undefined });
      let returned = false;

      return {
        async next(): Promise<IteratorResult<ObservedPages<T>>> {
          if (refused !== undefined && phase !== "done") {
            phase = "done";
            release();
            throw refused;
          }
          if (phase === "cache") {
            phase = "network";
            const hits: Page<T>[] = [];
            const cacheOnly = passOptions(options, "cache-only", signal);
            try {
              let continuation: string | undefined;
              do {
                const page = await readPage(continuation, cacheOnly);
                hits.push(page);
                continuation = page.next ?? undefined;
              } while (continuation && hits.length < maxPages && !returned);
            } catch (error) {
              // The caller cancelled: the stream ends with the cancellation,
              // and no network pass starts.
              if (!returned && options?.signal?.aborted) {
                phase = "done";
                release();
                throw error;
              }
              // A miss or an unusable entry: the cached prefix stands.
            }
            if (returned) return done();
            if (hits.length > 0) {
              const last = hits[hits.length - 1]!;
              return { done: false, value: { pages: hits, source: "cache", complete: last.next === null, notModified: false } };
            }
          }
          if (phase === "network") {
            phase = "done";
            const pages: Page<T>[] = [];
            const pass = networkPass(signal);
            const networkOnly = passOptions(options, "network-only", pass.signal);
            try {
              let continuation: string | undefined;
              do {
                const page = await readPage(continuation, networkOnly);
                if (returned) return done();
                pages.push(page);
                continuation = page.next ?? undefined;
              } while (continuation && pages.length < maxPages);
              return {
                done: false,
                value: { pages, source: "network", complete: continuation === undefined, notModified: pass.notModified() },
              };
            } finally {
              release();
            }
          }
          return done();
        },
        async return(): Promise<IteratorResult<ObservedPages<T>>> {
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
