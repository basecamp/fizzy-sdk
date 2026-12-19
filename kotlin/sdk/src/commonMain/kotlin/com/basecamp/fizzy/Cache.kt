package com.basecamp.fizzy

import io.ktor.util.AttributeKey
import kotlin.concurrent.Volatile
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/**
 * The per-call cache policy (basecamp-sdk SPEC.md §13 "Cache Policy and
 * Reactive Reads"), carried as a [RequestOptions] value under [Key]. It and
 * [FreshnessMode.Key] are the only value keys the SDK reads. Each value means
 * what the matching RFC 9111 request directive means, one request wide. It has no effect on a request that is not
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

/** Where an [Observed] value came from. */
enum class ObservedSource { Cache, Network }

/**
 * One emission of [FizzyClient.observe] (basecamp-sdk SPEC.md §13 "Reactive
 * reads").
 *
 * [notModified] is true only on a [ObservedSource.Network] emission whose
 * every GET was a revalidation: a 304 the SDK's ETag store answered with its
 * stored 200 ([FizzyClientBuilder.enableCache]), or, under an app executor, a
 * 2xx with [ExecutorResponse.notModified] set (SPEC §13 "Revalidated
 * responses"). One fresh answer, a failed or cancelled GET, a cache-only
 * answer, or an executor that leaves the flag false makes it false, as does a
 * read that sent nothing. Always false on a [ObservedSource.Cache] emission.
 *
 * Each of those GETs was answered 304 for what the store (or the executor's
 * cache) held when it was sent, so [value] was built from what was stored
 * then. Usually that is the cache emission's value, but another read can
 * refresh the store between the passes, so the two are not promised equal.
 * After a flagged emission an app may skip a redraw only if it rendered this
 * flow's cache emission and nothing else wrote the store meanwhile; when
 * unsure, render.
 */
data class Observed<out T>(
    val value: T,
    val source: ObservedSource,
    val notModified: Boolean = false,
)

/**
 * One emission of [FizzyClient.observePages] (basecamp-sdk SPEC.md §13
 * "Reactive reads").
 *
 * [pages] are in order from the first page. On a [ObservedSource.Cache]
 * emission they are the stored prefix of the list, and [complete] says whether
 * the last of them had no next page; on the [ObservedSource.Network] emission
 * they are the walk from the first page, and [complete] says the same of its
 * last page: false when the client's `maxPages` stopped the walk short of the
 * end (SPEC §8 truncation), so a caller reconciling on [complete] never drops
 * what it did not read.
 *
 * [notModified] is [Observed.notModified]'s rule over the network walk: true
 * when every page's request was a revalidation, so the pages were built from
 * what the store held when each was requested, not necessarily the cache
 * emission's pages; skip a redraw on it only as [Observed.notModified] says.
 * Always false on a [ObservedSource.Cache] emission.
 */
data class ObservedPages<T>(
    val pages: List<Page<T>>,
    val source: ObservedSource,
    val complete: Boolean,
    val notModified: Boolean = false,
)

/**
 * Records, for one [FizzyClient.observe] or [FizzyClient.observePages]
 * network pass, whether every GET it made was a revalidation (basecamp-sdk
 * SPEC.md §13 "Reactive reads"): a 304 the SDK's ETag store answered, or an
 * app executor's 2xx with [ExecutorResponse.notModified] set. A
 * coroutine-context element rather than a [RequestOptions] value, so no
 * caller-visible key exists for it; the request path writes it once per GET,
 * on its final outcome.
 */
internal class ObserveRecorder(
    private val counting: Boolean = true,
) : AbstractCoroutineContextElement(ObserveRecorder) {
    companion object : CoroutineContext.Key<ObserveRecorder> {
        /**
         * Installed around an app executor's `execute`, so a client the
         * executor uses inside it records nothing into the outer pass: what
         * the pass counts is the response the executor returns, flag and all.
         */
        val Detached = ObserveRecorder(counting = false)
    }

    @Volatile private var sawRequest = false
    @Volatile private var sawFresh = false

    fun record(revalidated: Boolean) {
        if (!counting) return
        sawRequest = true
        if (!revalidated) sawFresh = true
    }

    val notModified: Boolean get() = sawRequest && !sawFresh
}
