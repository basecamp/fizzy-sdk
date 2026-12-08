package com.basecamp.fizzy

import io.ktor.util.AttributeKey

/**
 * The per-call cache policy (basecamp-sdk SPEC.md §13 "Cache Policy and
 * Reactive Reads"), carried as a [RequestOptions] value under [Key] — the only
 * value key the SDK reads. Each value means what the matching RFC 9111 request
 * directive means, one request wide. It has no effect on a request that is not
 * a GET, and an app executor handed a non-GET sees [Default] in its options.
 *
 * ```kotlin
 * account.boards.list(requestOptions = RequestOptions.with(CachePolicy.Key, CachePolicy.CacheOnly))
 * ```
 *
 * A GET under [CacheOnly] or [NetworkOnly] carries `Cache-Control:
 * only-if-cached` or `no-cache`, set before the caller's headers (a caller
 * `Cache-Control` replaces it), and the transport — or an app executor — sees
 * the key with the other values. With the SDK's ETag store
 * ([FizzyClientBuilder.enableCache]) a [CacheOnly] read is answered from the
 * store and sends nothing (basecamp-sdk SPEC §17).
 */
enum class CachePolicy {
    /** Revalidate: send the stored validator; a 304 is answered from the store. */
    Default,

    /** `only-if-cached`: answer from the store and send nothing; nothing stored is [FizzyException.CacheMiss]. */
    CacheOnly,

    /**
     * `no-cache` (RFC 9111 §5.2.1.4): go to the origin before using anything
     * stored; the stored validator may be sent and a 304 confirms what is
     * stored; store what comes back.
     */
    NetworkOnly,
    ;

    companion object {
        /** The [RequestOptions] key the SDK reads the policy from. */
        val Key: AttributeKey<CachePolicy> = AttributeKey("com.basecamp.fizzy.CachePolicy")
    }
}

/**
 * The `Cache-Control` a GET carries for [policy] (basecamp-sdk SPEC §13 "No SDK
 * store"), or null for none.
 */
internal fun cacheControlFor(policy: CachePolicy): String? = when (policy) {
    CachePolicy.CacheOnly -> "only-if-cached"
    CachePolicy.NetworkOnly -> "no-cache"
    CachePolicy.Default -> null
}
