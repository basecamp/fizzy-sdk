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
 * send (basecamp-sdk SPEC §17).
 */

import type { RequestOptions } from "../request-options.js";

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
