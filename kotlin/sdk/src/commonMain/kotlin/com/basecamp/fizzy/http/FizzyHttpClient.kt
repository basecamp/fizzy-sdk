package com.basecamp.fizzy.http

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.Metadata
import io.ktor.client.*
import io.ktor.client.call.save
import io.ktor.client.request.*
import io.ktor.client.statement.*
import io.ktor.http.*
import io.ktor.client.plugins.HttpRequestTimeoutException
import io.ktor.client.plugins.ResponseException
import io.ktor.client.plugins.onUpload
import io.ktor.http.content.ByteArrayContent
import io.ktor.util.AttributeKey
import io.ktor.http.content.OutgoingContent
import io.ktor.utils.io.ByteWriteChannel
import io.ktor.utils.io.copyTo
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json

/**
 * Wraps [HttpClient] with Fizzy-specific behavior: authentication,
 * hooks, retry, and error mapping.
 *
 * This is an internal implementation detail. SDK consumers interact with
 * [FizzyClient] and service classes, not this wrapper.
 */
internal class FizzyHttpClient(
    val httpClient: HttpClient,
    private val authStrategy: AuthStrategy,
    private val config: FizzyConfig,
    private val hooks: FizzyHooks,
    internal val json: Json,
    /**
     * The per-attempt budget the SDK's own HttpTimeout enforces, rendered
     * beside a projected timeout; null when the caller supplied the
     * [HttpClient], whose budget the SDK does not know.
     */
    private val requestTimeoutMillis: Long? = null,
    /**
     * The app's executor (basecamp-sdk SPEC §13 "Request Executor"), or null
     * for the SDK's own stack. With one, [httpClient] is the materializer and
     * every request goes to [executor] exactly once, through [executeOnce].
     */
    internal val executor: RequestExecutor? = null,
    /**
     * The ETag store (basecamp-sdk SPEC §17), when the client was built with
     * `enableCache`; null otherwise, and always null under an app executor.
     * Only the SDK's own GETs use it.
     */
    private val etagCache: ETagCache? = null,
) {
    /** The client's read-your-writes jar (README, "Read-your-writes tokens"), shared by its account clients. */
    internal val freshAfter: FreshAfterJar = FreshAfterJar()

    /**
     * Whether this client's API origin honours `Idempotency-Key` (README,
     * "Idempotency keys", "Support, per origin"), shared by its account clients.
     */
    internal val idempotency: IdempotencySupport = IdempotencySupport()

    /**
     * Sends the probe (README, "Idempotency keys", "Probe on ambiguity"): one
     * `GetMyIdentity`, through the generated method and this stack. Set by
     * [FizzyClient]; null sends none.
     */
    internal var probe: (suspend () -> Unit)? = null

    /** Whether the client has the SDK's ETag store: an observe's cache pass has something to read. */
    internal val hasStore: Boolean get() = etagCache != null

    /** Answers a read from the store as the [HttpResponse] the service layer reads; sends nothing. */
    private val storeAnswers: Lazy<HttpClient> = lazy { materializerClient() }

    /** Releases what the store's answers were built with, if any were. */
    internal fun closeStore() {
        if (storeAnswers.isInitialized()) storeAnswers.value.close()
    }

    /**
     * One GET's part in the ETag store, set as its first hop is built on each
     * attempt: the key (from the credentials the auth strategy just set) and
     * the entry whose validator the request carries, if any.
     */
    internal class StoreRead(val cache: ETagCache) {
        var key: ETagCache.Key? = null
        var entry: ETagCache.Entry? = null

        /** Whether the hop built last, the one the final response answers, was a redirect's. */
        var redirected = false
    }

    /**
     * Runs the auth strategy on [request]. Ktor refuses a header value carrying a control
     * character with an IllegalHeaderValueException that keeps the value and quotes it in its
     * message, and a credential is exactly what a strategy sets, so the refusal is passed on
     * without it, without the exception as its cause, and without a status. Only that refusal:
     * anything else the strategy or its token provider throws goes on as it was.
     *
     * [BearerAuth] judges its own header write, so a provider's failure, Ktor's refusal of a
     * header in a request the provider makes included, is never taken for it. A custom
     * strategy is judged whole: the SDK cannot tell its header writes from anything else in
     * it that Ktor refuses.
     */
    private suspend fun authenticate(request: HttpRequestBuilder) {
        val strategy = authStrategy
        // Detached, as an app executor's execute is (see executeOnce): a GET
        // the strategy or its token provider makes on another client is not
        // one of an observe pass's reads (basecamp-sdk SPEC §13 "Reactive reads").
        // Caught inside and rethrown outside, as executeOnce does: what the
        // strategy throws reaches the caller as itself, not a recovered copy.
        if (currentCoroutineContext()[ObserveRecorder] != null) {
            withContext(ObserveRecorder.Detached) { runCatching { authenticateAs(strategy, request) } }.getOrThrow()
        } else {
            authenticateAs(strategy, request)
        }
    }

    private suspend fun authenticateAs(strategy: AuthStrategy, request: HttpRequestBuilder) {
        if (strategy is BearerAuth) strategy.authenticate(request)
        else refusingUnsendableValue { strategy.authenticate(request) }
    }

    /**
     * Executes an HTTP request with authentication, returning the raw [HttpResponse].
     *
     * Auth headers and User-Agent are injected automatically.
     */
    suspend fun request(
        method: HttpMethod,
        url: String,
        body: String? = null,
        requestOptions: RequestOptions = RequestOptions.Default,
        store: StoreRead? = null,
        /** The call's keyed state, its key minted once outside the retry loop (README, "Idempotency keys"). */
        keyed: KeyedCall? = null,
    ): HttpResponse {
        // Hops of this attempt so far: a chain is redirected from its second
        // hop on, even one that comes back to the requested URL (A -> B -> A).
        var hop = 0
        val cacheOnly = requestOptions.cachePolicyFor(method) == CachePolicy.CacheOnly
        val supportOnly = currentCoroutineContext()[ProbeMarker] != null
        // Whether this hop's response was observed off the wire, before its
        // body was read: a body that then fails to arrive loses no token or
        // support word its headers carried.
        var observedHop = false
        val response = followOnOrigin(method, url) { target ->
            val firstHop = hop++ == 0
            observedHop = false
            try {
                // Streamed, so the status is seen before the body is read: a
                // refusal evicts the entry even when its body then fails to
                // arrive and settle never runs (basecamp-sdk SPEC §17). The
                // body is then buffered as request() buffers it.
                httpClient.prepareRequest(target) {
                    this.method = method
                    authenticate(this)
                    // Keyed on what the strategy set, so the store's validator is
                    // only ever sent for the identity that stored it. The first
                    // hop only: the entry is the requested URL's.
                    // A redirect hop is another resource, authenticated afresh: its
                    // answer is never stored or answered from the store (fizzy's rule
                    // in every SDK), so only the first hop is keyed, and once a
                    // chain has redirected it stays redirected.
                    if (store != null) store.redirected = !firstHop
                    if (store != null && firstHop) {
                        val key = ETagCache.Key(url, credentialsOf(headers.build()))
                        val entry = store.cache.get(key)
                        store.key = key
                        store.entry = entry
                        entry?.let { header(HttpHeaders.IfNoneMatch, it.etag) }
                    }
                    header(HttpHeaders.UserAgent, config.userAgent)
                    header(HttpHeaders.Accept, "application/json")
                    if (body != null) {
                        header(HttpHeaders.ContentType, "application/json")
                        setBody(body)
                    }
                    // basecamp-sdk SPEC §13 "Cache Policy": the policy in HTTP's
                    // terms, set before the caller's headers so a caller
                    // Cache-Control replaces it.
                    if (method == HttpMethod.Get) {
                        cacheControlFor(requestOptions.cachePolicy)?.let { header(HttpHeaders.CacheControl, it) }
                    }
                    // Read-your-writes tokens on a read, and a keyed call's
                    // minted key, after the SDK's headers and before the
                    // caller's, which replace them. Neither is a caller
                    // header: the store, keyed above, still applies.
                    attachFreshAfter(method, requestOptions) { name, value -> headers[name] = value }
                    setIdempotencyKey(this, keyed)
                    applyRequestOptions(this, requestOptions)
                }.execute { response ->
                    if (store != null && response.status.value in ETagCache.EVICTING_STATUSES) {
                        store.key?.let { store.cache.remove(it) }
                    }
                    observeResponse(
                        response.request.headers, response.request.url.toString(),
                        response.status.value, response.headers,
                        cacheOnly = cacheOnly, supportOnly = supportOnly,
                    )
                    observedHop = true
                    response.call.save().response
                }
            } catch (e: ResponseException) {
                // External HttpClient with expectSuccess=true throws on non-2xx.
                // Return the response so the SDK's error classification runs.
                e.response
            }
        }
        // What the wire response tells the client, read before the store
        // settles it into a stored answer and before anything maps it,
        // whatever its status: above, off the wire, or here for a response
        // an expectSuccess client threw.
        if (!observedHop) {
            observeResponse(
                response.request.headers, response.request.url.toString(),
                response.status.value, response.headers,
                cacheOnly = cacheOnly, supportOnly = supportOnly,
            )
        }
        return response
    }

    /**
     * Sends [send] to [url], following redirects only while they stay on the API
     * origin. Ktor's own redirect following is off on every client the SDK uses
     * (see FizzyClient): it strips only Authorization when a hop changes authority,
     * so a Cookie or any header an [AuthStrategy] set rode along to the new origin.
     *
     * Follows what Ktor's HttpRedirect followed — GET and HEAD, on 301, 302, 303,
     * 307 and 308 with a Location — re-sending through [send], which authenticates
     * each hop afresh. A redirect off the origin, on any method, is refused with a
     * usage error naming only the target's origin (a redirect's path and query can be
     * signed) before anything is sent there; it is not retried. So is one whose
     * Location carries userinfo or does not parse.
     *
     * After those refusals, a write's redirect (any method but GET or HEAD) is never
     * followed, whatever its status (basecamp-sdk SPEC §13 "Redirect Handling"): its
     * 3xx is returned as the answer, which the service layer surfaces as api_error
     * with the status and request id, and which no retry policy resends (3xx is not
     * a retryable status). A 307 or 308 would resend the body to a target the caller
     * never chose; a 301, 302 or 303 would become a bodiless GET whose 200 reads as
     * the write's success.
     */
    private suspend fun followOnOrigin(
        method: HttpMethod,
        url: String,
        send: suspend (String) -> HttpResponse,
    ): HttpResponse {
        val origin = Url(config.baseUrl)
        var target = url
        var hops = 0
        while (true) {
            val response = send(target)
            val location = response.headers[HttpHeaders.Location]
            if (response.status.value !in REDIRECT_STATUS_CODES || location.isNullOrBlank()) return response
            val next = try {
                // As Ktor's HttpRedirect resolves it: the hop's query is the Location's own.
                // Resolved against the URL this hop was sent to, which a caller's
                // configure may have moved within the origin, not the one built for it.
                URLBuilder(response.request.url).apply {
                    parameters.clear()
                    takeFrom(location)
                    // As HttpRedirect: a reference without a path keeps the request
                    // path as is (RFC 3986, section 5.2.2).
                    if (location.substringBefore('#').substringBefore('?').isNotEmpty()) {
                        encodedPathSegments = encodedPathSegments.removeDotSegments()
                    }
                }.build()
            } catch (e: Exception) {
                throw FizzyException.Usage("Redirect to an unparsable Location refused")
            }
            if (!sameOrigin(next, origin)) {
                // Ktor parses an opaque URL (data:, about:) into the host, so only an
                // http(s) target's origin is safe to name.
                val shown = if (next.protocol.name.lowercase() in setOf("http", "https")) {
                    displayOrigin(next.toString())
                } else {
                    "a non-HTTP URL"
                }
                throw FizzyException.Usage("Redirect off the Fizzy origin to $shown refused")
            }
            if (next.user != null || next.password != null) {
                throw FizzyException.Usage("Redirect to a Location carrying userinfo refused")
            }
            // A write's redirect is its answer, never followed (see above).
            if (method != HttpMethod.Get && method != HttpMethod.Head) return response
            if (++hops > MAX_REDIRECTS) {
                throw FizzyException.Network("Stopped after $MAX_REDIRECTS redirects")
            }
            target = next.toString()
        }
    }

    /**
     * Executes an HTTP request, applying retry logic for retryable errors.
     * Idempotent HTTP methods (GET, PUT, PATCH, DELETE, HEAD) are always retried.
     * POST is retried only when per-operation metadata marks it as idempotent.
     */
    suspend fun requestWithRetry(
        method: HttpMethod,
        url: String,
        body: String? = null,
        attempt: Int = 1,
        operationName: String? = null,
        requestOptions: RequestOptions = RequestOptions.Default,
        operation: OperationInfo? = null,
    ): HttpResponse {
        val name = operationNameOf(operation, operationName)
        // Minted once per call, before the first attempt (README, "Idempotency keys").
        val keyed = keyedCallFor(method, name, requestOptions)
        val response = when {
            executor != null -> executeKeyed(keyed) { key ->
                buildExecutorRequest(
                    operation, operationName, method, url,
                    body?.let { RequestBody.bytes(it.encodeToByteArray(), "application/json") },
                    requestOptions, idempotencyKey = key,
                )
            }
            method != HttpMethod.Get -> requestRetrying(method, url, attempt, operationName, keyed = keyed) {
                request(method, url, body, requestOptions, keyed = keyed)
            }
            else -> readWithRetry(url, body, attempt, operationName, requestOptions)
        }
        refuseOutcomeUnknown(response)
        requireFresh(method, requestOptions, response)
        return response
    }

    /** A GET on the SDK's own stack, counted by an observe network pass. */
    private suspend fun readWithRetry(
        url: String,
        body: String?,
        attempt: Int,
        operationName: String?,
        requestOptions: RequestOptions,
    ): HttpResponse {
        // An observe network pass counts every GET once, on its final outcome
        // (basecamp-sdk SPEC §13 "Reactive reads"): a revalidation only when
        // the store answered the origin's 304; anything else, a failure or a
        // cancellation included, leaves the emission fresh.
        val recorder = currentCoroutineContext()[ObserveRecorder]
            ?: return storeGet(url, body, attempt, operationName, requestOptions)
        val response = try {
            storeGet(url, body, attempt, operationName, requestOptions)
        } catch (e: Throwable) {
            recorder.record(revalidated = false)
            throw e
        }
        recorder.record(revalidated = response.request.attributes.contains(RevalidatedKey))
        return response
    }

    /** A GET on the SDK's own stack, through the ETag store when the client has one. */
    private suspend fun storeGet(
        url: String,
        body: String?,
        attempt: Int,
        operationName: String?,
        requestOptions: RequestOptions,
    ): HttpResponse {
        val method = HttpMethod.Get
        val cache = etagCache
            ?: return requestRetrying(method, url, attempt, operationName) { request(method, url, body, requestOptions) }
        val policy = requestOptions.cachePolicyFor(method)
        // A cache-only read answered here suspends on nothing that checks
        // cancellation: a caller already cancelled gets its cancellation, not
        // the stored answer or cache_miss.
        if (policy == CachePolicy.CacheOnly) currentCoroutineContext().ensureActive()
        // basecamp-sdk SPEC §13, §17: a call carrying configure or a caller
        // header is not the store's. Nothing local answers it, so cache-only
        // is a miss, sent nowhere.
        if (requestOptions.stepsAsideFromStore) {
            if (policy == CachePolicy.CacheOnly) throw cacheMissUnsent()
            return requestRetrying(method, url, attempt, operationName) { request(method, url, body, requestOptions) }
        }
        if (policy == CachePolicy.CacheOnly) return answerFromStore(cache, url)
        val read = StoreRead(cache)
        // Settled inside the attempt, so its request-end hook reports what the
        // caller receives: a revalidated 304 as the stored 200, fromCache.
        return requestRetrying(method, url, attempt, operationName) {
            settle(read, request(method, url, body, requestOptions, read))
        }
    }

    /**
     * A cache-only GET under the store (basecamp-sdk SPEC §13): answered from
     * the entry for this identity, or [FizzyException.CacheMiss], without
     * sending anything. The auth strategy runs on a request that is never
     * sent, to name the identity the entry is keyed by. No request hooks fire:
     * there is no request.
     */
    private suspend fun answerFromStore(cache: ETagCache, url: String): HttpResponse {
        val probe = HttpRequestBuilder().apply {
            this.method = HttpMethod.Get
            this.url.takeFrom(url)
            authenticate(this)
        }
        val entry = cache.get(ETagCache.Key(url, credentialsOf(probe.headers.build())))
            ?: throw cacheMissUnsent()
        return stored(entry, Headers.Empty, entry.url)
    }

    /**
     * Settles a GET's final response against the store (basecamp-sdk SPEC §17
     * "Cache Algorithm"): a 304 to the request that carried the entry's
     * validator is the entry, as a 200, with the 304's headers and its own
     * Link and X-Total-Count winning over the entry's, at the 304's final URL;
     * a change to the ETag, Link, X-Total-Count or final URL is stored back
     * over that entry only. A 2xx with an ETag is stored with its Link,
     * X-Total-Count and final URL. 401, 403, 404 and 410 remove the entry.
     */
    private suspend fun settle(read: StoreRead, response: HttpResponse): HttpResponse {
        val key = read.key ?: return response
        val cache = read.cache
        // A redirected answer is not the requested URL's: nothing stored, no
        // 304 answered, and the entry, which the URL no longer serves, removed.
        // So is one whose request reports another URL: a transport beneath
        // the SDK (an app's Ktor plugin, say) moved or redirected it.
        if (read.redirected || response.request.url.toString() != Url(key.url).toString()) {
            cache.remove(key)
            return response
        }
        val status = response.status.value
        val entry = read.entry
        val finalUrl = response.request.url.toString()
        // README, "Read-your-writes tokens": a response carrying
        // Freshness: stale is returned and never stored, and a stale 304
        // answers from the entry it validated without storing anything back.
        val stale = FreshAfterJar.freshnessOf(response.headers) == "stale"
        when {
            status == 304 && entry != null && response.request.headers[HttpHeaders.IfNoneMatch] == entry.etag -> {
                val merged = ETagCache.Entry(
                    etag = response.headers[HttpHeaders.ETag]?.takeIf { it.isNotEmpty() } ?: entry.etag,
                    body = entry.body,
                    link = linkHeaderValue(response.headers) ?: entry.link,
                    totalCount = response.headers[TOTAL_COUNT] ?: entry.totalCount,
                    url = finalUrl,
                )
                if (!stale && (merged.etag != entry.etag || merged.link != entry.link ||
                        merged.totalCount != entry.totalCount || merged.url != entry.url)
                ) {
                    cache.revalidate(key, entry, merged)
                }
                return stored(merged, response.headers, finalUrl, revalidated = true)
            }
            status in ETagCache.EVICTING_STATUSES -> cache.remove(key)
            status in 200..299 && !stale -> response.headers[HttpHeaders.ETag]?.takeIf { it.isNotEmpty() }?.let { etag ->
                cache.put(key, ETagCache.Entry(
                    etag = etag,
                    body = response.readRawBytes(),
                    link = linkHeaderValue(response.headers),
                    totalCount = response.headers[TOTAL_COUNT],
                    url = finalUrl,
                ))
            }
        }
        return response
    }

    /**
     * A stored entry as a 200 at [url]: [headers] (a 304's, or none) with
     * the entry's Link and X-Total-Count where they carry none, and no
     * Content-Length, which described the 304's empty body.
     */
    private suspend fun stored(entry: ETagCache.Entry, headers: Headers, url: String, revalidated: Boolean = false): HttpResponse {
        val answer = HeadersBuilder().apply {
            headers.forEach { name, values ->
                if (!name.equals(HttpHeaders.ContentLength, ignoreCase = true)) appendAll(name, values)
            }
            if (!contains(HttpHeaders.ContentType)) set(HttpHeaders.ContentType, "application/json")
            if (!contains(HttpHeaders.Link)) entry.link?.let { set(HttpHeaders.Link, it) }
            if (!contains(TOTAL_COUNT)) entry.totalCount?.let { set(TOTAL_COUNT, it) }
        }.build()
        return storeAnswers.value.request(url) {
            method = HttpMethod.Get
            attributes.put(MaterializedResponseKey, ExecutorResponse(200, answer, entry.body, url))
            attributes.put(StoredAnswerKey, true)
            // The origin confirmed this entry with a 304 just now: not a
            // cache-only answer, which asked nothing of the origin.
            if (revalidated) attributes.put(RevalidatedKey, true)
        }
    }

    private fun cacheMissUnsent(): FizzyException.CacheMiss = FizzyException.CacheMiss(
        "The request asked cache-only and nothing was stored",
        "Read it with CachePolicy.Default or NetworkOnly to fetch it",
    )

    /**
     * One attempt of [send] and the retry decision on its response, shared by
     * the SDK's own path and [DefaultExecutor]'s. [idempotentOverride] and
     * [policy] are an [ExecutorRequest]'s word, over the method-and-metadata
     * rule and the operation's declared policy.
     *
     * [keyed] is a keyed create's call state (README, "Idempotency keys"):
     * retry-eligible while its origin honours keys, read at each decision;
     * the one probe after a lost response while support is unknown; a lost
     * response resent only while honoured. [resendLost] is the same resend
     * on [DefaultExecutor]'s stack, which has no call state: a keyed create
     * its client built as idempotent (its origin honoured keys) is resent
     * under the same key after a lost response, as the client's own stack
     * resends it. No other request is resent after a network error, as before.
     */
    private suspend fun requestRetrying(
        method: HttpMethod,
        url: String,
        attempt: Int,
        operationName: String?,
        idempotentOverride: Boolean? = null,
        policy: RetryPolicy? = null,
        keyed: KeyedCall? = null,
        resendLost: Boolean = false,
        send: suspend () -> HttpResponse,
    ): HttpResponse {
        val info = RequestInfo(method = method.value, url = url, attempt = attempt)
        hooks.safeOnRequestStart(info)

        // Retry eligibility: safe HTTP methods (GET, PUT, PATCH, DELETE, HEAD)
        // are always retryable, and the per-operation `idempotent` flag can
        // upgrade others. So can a keyed create's origin honouring keys, which
        // an attempt's own answer or a probe can change: read at each decision.
        val opConfig = operationName?.let { Metadata.operations[it] }
        val opRetry = opConfig?.retry
        fun isRetryable(): Boolean = idempotentOverride
            ?: (method in IDEMPOTENT_METHODS || opConfig?.idempotent == true ||
                (keyed != null && !keyed.resent && idempotency.honoured))
        // The probe is sent once (README, "Idempotency keys", "Probe on ambiguity").
        val probing = currentCoroutineContext()[ProbeMarker] != null
        val maxAttempts = if (probing) 1 else policy?.maxAttempts ?: computeMaxAttempts(config.maxRetries, opRetry?.maxRetries)
        val baseDelayMs = policy?.baseDelayMs ?: opRetry?.baseDelayMs ?: config.baseRetryDelay.inWholeMilliseconds
        val backoff = policy?.backoff ?: RetryPolicy.Backoff.from(opRetry?.backoff)

        val startTime = currentTimeMillis()
        val response: HttpResponse
        try {
            response = send()
        } catch (e: CancellationException) {
            // Cancellation ends the attempt too: one onRequestEnd per start.
            hooks.safeOnRequestEnd(info, RequestResult(
                statusCode = 0,
                duration = (currentTimeMillis() - startTime).millisToDuration(),
                error = e,
            ))
            throw e
        } catch (e: CallerCodeFailure) {
            throw callerFailureEnded(info, startTime, e)
        } catch (e: FizzyException) {
            // A refused redirect: the SDK's own verdict, already URL-free.
            hooks.safeOnRequestEnd(info, RequestResult(
                statusCode = 0,
                duration = (currentTimeMillis() - startTime).millisToDuration(),
                error = e,
            ))
            throw e
        } catch (e: Exception) {
            // Judged on the transport's own exception, before the projection
            // replaces it: a connection never made sent nothing.
            val sent = !isConnectFailure(e)
            // Projected once, before the request-end hook, so hooks and the
            // caller see the same URL-free shape.
            val projected = redactTransportError(e, url, config.baseUrl, requestTimeoutMillis)
            val duration = currentTimeMillis() - startTime
            hooks.safeOnRequestEnd(info, RequestResult(
                statusCode = 0,
                duration = duration.millisToDuration(),
                error = projected,
            ))
            val message = "Network error: ${projected.message}"
            val key = keyed?.sentKey
            if (keyed == null || key == null) {
                // DefaultExecutor's keyed create, idempotent by its client's
                // word: resent under the key it carries, as a keyed call is.
                if (resendLost && sent && e !is HttpRequestTimeoutException && attempt < maxAttempts &&
                    config.enableRetry && isRetryable()
                ) {
                    val delayMs = calculateBackoffDelay(baseDelayMs, attempt, backoff)
                    hooks.safeOnRetry(info, attempt + 1, FizzyException.Network(message = message, cause = projected), delayMs)
                    kotlinx.coroutines.delay(delayMs)
                    return requestRetrying(method, url, attempt + 1, operationName, idempotentOverride, policy, keyed, resendLost, send)
                }
                throw FizzyException.Network(message = message, cause = projected)
            }
            // A keyed create's response lost once its request may have reached
            // the server. HttpTimeout's request timeout spends the attempt's
            // own time, and is never resent nor probed for.
            val resendable = sent && e !is HttpRequestTimeoutException && attempt < maxAttempts
            // While support is unknown: one probe, which can make the create
            // retry-eligible (README, "Idempotency keys", "Probe on ambiguity").
            if (sent && !isRetryable()) probeSupport(keyed, canResend = resendable)
            if (resendable && config.enableRetry && isRetryable()) {
                val delayMs = calculateBackoffDelay(baseDelayMs, attempt, backoff)
                hooks.safeOnRetry(info, attempt + 1, FizzyException.Network(message = message, cause = projected), delayMs)
                kotlinx.coroutines.delay(delayMs)
                return requestRetrying(method, url, attempt + 1, operationName, idempotentOverride, policy, keyed, resendLost, send)
            }
            // A create's lost answer carries the key it sent, and is not
            // retryable: resent blind, it can create twice.
            throw FizzyException.Network(message, "Check your network connection", projected, retryable = false)
                .also { it.idempotencyKey = key }
        } catch (e: Throwable) {
            // An Error from auth, configure or the transport (a selectively
            // implemented strategy's NotImplementedError) is no transport
            // failure to project: it ends the attempt and passes as itself.
            hooks.safeOnRequestEnd(info, RequestResult(
                statusCode = 0,
                duration = (currentTimeMillis() - startTime).millisToDuration(),
                error = e,
            ))
            throw e
        }

        val duration = currentTimeMillis() - startTime
        hooks.safeOnRequestEnd(info, RequestResult(
            statusCode = response.status.value,
            duration = duration.millisToDuration(),
            fromCache = response.request.attributes.contains(StoredAnswerKey),
        ))

        val status = response.status.value

        val retryOn = policy?.retryOn ?: opRetry?.retryOn ?: RETRYABLE_STATUS_CODES
        // A 504 answering only-if-cached is RFC 9111's "nothing stored": the
        // request asked not to reach the origin, so a resend cannot change the
        // answer. Never retried, whatever the declared set.
        val cacheMiss = status == 504 && carriesOnlyIfCached(response.request.headers)
        // A write's same-origin 3xx comes back unfollowed (followOnOrigin): it
        // is the write's answer, and resending the write to the URL that
        // redirected it cannot change that. Terminal whatever the declared set,
        // so a caller's policy listing 302 or 307 sends the write once.
        val unfollowedWriteRedirect = status in 300..399 && method != HttpMethod.Get && method != HttpMethod.Head
        // README, "Idempotency keys", "Refusals": the error body's code, on a
        // keyed POST's 400 or 409.
        val sentKey = if (method == HttpMethod.Post) response.request.headers[IdempotencyKeys.HEADER] else null
        val refusal = if (sentKey != null && (status == 400 || status == 409)) IdempotencyKeys.errorCode(bodyTextOrNull(response)) else null
        // A 400 refusing the key the SDK minted: the request goes once more
        // without it, a new request that is never retried itself.
        if (keyed?.mintedKey != null && !keyed.resent && status == 400 && refusal == IdempotencyKeys.UNSUPPORTED &&
            sentKey == keyed.mintedKey
        ) {
            keyed.resent = true
            return requestRetrying(method, url, attempt + 1, operationName, idempotentOverride, policy, keyed, resendLost, send)
        }
        // A 409 `idempotency_in_progress` is the key's first attempt still
        // running, retried like a 503, after its Retry-After, on a call already
        // retry-eligible. Any other 409 is final.
        val inFlight = status == 409 && refusal == IdempotencyKeys.IN_PROGRESS
        val shouldRetry = config.enableRetry && isRetryable() && !cacheMiss && !unfollowedWriteRedirect &&
            (status in retryOn || inFlight)

        if (shouldRetry && attempt < maxAttempts) {
            val retryAfter = parseRetryAfter(response.headers["Retry-After"])
            // A keyed create's 503 is the server's idempotency_unavailable,
            // whose Retry-After names when the key's store is back.
            val delayMs = if ((status == 429 || inFlight || (sentKey != null && status == 503)) && retryAfter != null) {
                retryAfter.toLong() * 1000
            } else {
                calculateBackoffDelay(baseDelayMs, attempt, backoff)
            }

            hooks.safeOnRetry(info, attempt + 1, FizzyException.Api(
                "HTTP $status", status
            ), delayMs)

            kotlinx.coroutines.delay(delayMs)
            return requestRetrying(method, url, attempt + 1, operationName, idempotentOverride, policy, keyed, resendLost, send)
        }

        return response
    }

    /**
     * Executes an HTTP request with a binary body and explicit Content-Type.
     *
     * Auth headers and User-Agent are injected automatically.
     */
    suspend fun requestBinary(
        method: HttpMethod,
        url: String,
        data: ByteArray,
        contentType: String,
        requestOptions: RequestOptions = RequestOptions.Default,
    ): HttpResponse = followOnOrigin(method, url) { target ->
        try {
            httpClient.request(target) {
                this.method = method
                authenticate(this)
                header(HttpHeaders.UserAgent, config.userAgent)
                header(HttpHeaders.Accept, "application/json")
                header(HttpHeaders.ContentType, contentType)
                setBody(data)
                applyRequestOptions(this, requestOptions)
            }
        } catch (e: ResponseException) {
            e.response
        }
    }

    /**
     * Executes a binary upload request with hooks but no retry (POST is not idempotent).
     */
    suspend fun requestBinaryWithRetry(
        method: HttpMethod,
        url: String,
        data: ByteArray,
        contentType: String,
        attempt: Int = 1,
        requestOptions: RequestOptions = RequestOptions.Default,
        operation: OperationInfo? = null,
    ): HttpResponse {
        if (executor != null) {
            return executeOnce(buildExecutorRequest(
                operation, operation?.operation, method, url, RequestBody.bytes(data, contentType), requestOptions,
            ))
        }
        val info = RequestInfo(method = method.value, url = url, attempt = attempt)
        hooks.safeOnRequestStart(info)

        val startTime = currentTimeMillis()
        val response: HttpResponse
        try {
            response = requestBinary(method, url, data, contentType, requestOptions)
        } catch (e: CancellationException) {
            // Cancellation ends the attempt too: one onRequestEnd per start.
            hooks.safeOnRequestEnd(info, RequestResult(
                statusCode = 0,
                duration = (currentTimeMillis() - startTime).millisToDuration(),
                error = e,
            ))
            throw e
        } catch (e: CallerCodeFailure) {
            throw callerFailureEnded(info, startTime, e)
        } catch (e: FizzyException) {
            // A refused redirect: the SDK's own verdict, already URL-free.
            hooks.safeOnRequestEnd(info, RequestResult(
                statusCode = 0,
                duration = (currentTimeMillis() - startTime).millisToDuration(),
                error = e,
            ))
            throw e
        } catch (e: Exception) {
            // Projected once, before the request-end hook, so hooks and the
            // caller see the same URL-free shape.
            val projected = redactTransportError(e, url, config.baseUrl, requestTimeoutMillis)
            val duration = currentTimeMillis() - startTime
            hooks.safeOnRequestEnd(info, RequestResult(
                statusCode = 0,
                duration = duration.millisToDuration(),
                error = projected,
            ))
            throw FizzyException.Network(
                message = "Network error: ${projected.message}",
                cause = projected,
            )
        } catch (e: Throwable) {
            // An Error from auth, configure or the transport (a selectively
            // implemented strategy's NotImplementedError) is no transport
            // failure to project: it ends the attempt and passes as itself.
            hooks.safeOnRequestEnd(info, RequestResult(
                statusCode = 0,
                duration = (currentTimeMillis() - startTime).millisToDuration(),
                error = e,
            ))
            throw e
        }

        val duration = currentTimeMillis() - startTime
        hooks.safeOnRequestEnd(info, RequestResult(
            statusCode = response.status.value,
            duration = duration.millisToDuration(),
        ))

        // POST is not idempotent, so no retry for binary uploads
        return response
    }

    /**
     * Applies the call's [RequestOptions] (basecamp-sdk SPEC §13 "Per-Call Request
     * Options") as the builder's last step: after authentication and the SDK's
     * own headers, so caller headers replace same-named non-owned ones and
     * `configure` sees the SDK's final request. Runs inside every attempt and
     * every same-origin redirect hop, so each carries the same options.
     *
     * A throwing `configure` is caller code failing, not the transport: it is
     * tagged [CallerCodeFailure] so the retry loop surfaces it raw, on the
     * attempt that raised it, instead of projecting it as a network error.
     * The SDK's own refusals (a configure that moved the origin or method) are
     * [FizzyException.Usage] and pass as they are.
     */
    private fun applyRequestOptions(builder: HttpRequestBuilder, requestOptions: RequestOptions, applyHeaders: Boolean = true) {
        try {
            requestOptions.applyTo(builder, applyHeaders)
        } catch (e: CancellationException) {
            throw e
        } catch (e: FizzyException) {
            throw e
        } catch (e: Exception) {
            throw CallerCodeFailure(e)
        }
    }

    /** Ends the attempt's request hook with the caller's own error and returns it, unwrapped. */
    private fun callerFailureEnded(info: RequestInfo, startTime: Long, failure: CallerCodeFailure): Throwable {
        hooks.safeOnRequestEnd(info, RequestResult(
            statusCode = 0,
            duration = (currentTimeMillis() - startTime).millisToDuration(),
            error = failure.cause,
        ))
        return failure.cause
    }

    // ------------------------------------------------------------------
    // Request executor (basecamp-sdk SPEC §13 "Request Executor")
    // ------------------------------------------------------------------

    /**
     * Describes one request as the SDK built it: the three descriptive
     * headers, then the caller's validated headers (which replace a
     * same-named one). No Authorization, no session Cookie.
     */
    internal fun buildExecutorRequest(
        operation: OperationInfo?,
        operationName: String?,
        method: HttpMethod,
        url: String,
        body: RequestBody?,
        requestOptions: RequestOptions,
        /** The `Idempotency-Key` the SDK minted for the call, set before the caller's headers (README, "Idempotency keys"). */
        idempotencyKey: String? = null,
    ): ExecutorRequest {
        val info = operation ?: OperationInfo(
            service = "",
            operation = operationName ?: "",
            resourceType = "",
            isMutation = method != HttpMethod.Get && method != HttpMethod.Head,
        )
        val opConfig = Metadata.operations[info.operation]
        val headers = HeadersBuilder().apply {
            set(HttpHeaders.UserAgent, config.userAgent)
            set(HttpHeaders.Accept, "application/json")
            if (body != null) set(HttpHeaders.ContentType, body.contentType)
            // basecamp-sdk SPEC §13 "Cache Policy": the directive rides the
            // request too, before the caller's headers, so an executor that
            // keys on either sees it.
            if (method == HttpMethod.Get) {
                cacheControlFor(requestOptions.cachePolicy)?.let { set(HttpHeaders.CacheControl, it) }
            }
            // After the SDK's own headers, before the caller's, which replace them.
            attachFreshAfter(method, requestOptions) { name, value -> set(name, value) }
            idempotencyKey?.let { set(IdempotencyKeys.HEADER, it) }
            for ((name, value) in requestOptions.headers) {
                names().filter { it.equals(name, ignoreCase = true) }.forEach { remove(it) }
                set(name, value)
            }
        }.build()
        // Decided once, when the call's request is built (README, "Idempotency
        // keys", "Retry"): a keyed create is idempotent while its origin
        // honours keys, under its declared block.
        val idempotent = method in IDEMPOTENT_METHODS || opConfig?.idempotent == true ||
            (method == HttpMethod.Post && opConfig?.idempotent == false && headers[IdempotencyKeys.HEADER] != null &&
                idempotency.honoured)
        return ExecutorRequest(
            operation = info,
            method = method,
            url = url,
            headers = headers,
            body = body,
            idempotent = idempotent,
            // A cache policy is a GET's: a write's executor sees default.
            requestOptions = requestOptions.forMethod(method),
            retryPolicy = retryPolicyFor(opConfig?.retry, idempotent),
        )
    }

    /**
     * The operation's own policy, as the default stack would apply it for this
     * client: the same per-operation values, the same cap from
     * [FizzyConfig.maxRetries], and one attempt when the request is not
     * retry-eligible or retry is off.
     */
    private fun retryPolicyFor(opRetry: Metadata.RetryConfig?, idempotent: Boolean): RetryPolicy = RetryPolicy(
        maxAttempts = if (idempotent && config.enableRetry) {
            computeMaxAttempts(config.maxRetries, opRetry?.maxRetries)
        } else {
            1
        },
        retryOn = opRetry?.retryOn ?: RETRYABLE_STATUS_CODES,
        baseDelayMs = opRetry?.baseDelayMs ?: config.baseRetryDelay.inWholeMilliseconds,
        backoff = RetryPolicy.Backoff.from(opRetry?.backoff),
    )

    /**
     * Hands [request] to the app's [executor] exactly once, whatever comes
     * back, and maps the outcome: a response of any status is returned for
     * the caller's status mapping; [ExecutorException.CacheMiss] is
     * `cache_miss`; [ExecutorException.Timeout] is a retryable `network`
     * (never resent here); cancellation propagates as is; a [FizzyException]
     * passes as itself; any other throwable, an [Error] such as
     * [NotImplementedError] included, is the app's own and reaches the caller,
     * and onRequestEnd, as the same instance, unwrapped (basecamp-sdk #1172).
     * Request hooks fire once, with attempt 1, start and end paired whatever is
     * thrown; onRetry never.
     */
    internal suspend fun executeOnce(
        request: ExecutorRequest,
        /** The `Idempotency-Key` [request] carries as a keyed create, which the mapped error names. */
        sentKey: String? = null,
    ): HttpResponse {
        val executor = checkNotNull(executor) { "executeOnce needs an app executor" }
        // configure mutates the default stack's native request, which an app
        // executor never builds: refused before execute.
        if (request.requestOptions.configure != null) {
            throw FizzyException.Usage(
                "Request options configure is not supported with an app request executor; " +
                    "the executor receives the whole request and the call's options instead"
            )
        }
        requireSameOrigin(request.url)

        val info = RequestInfo(method = request.method.value, url = request.url, attempt = 1)
        hooks.safeOnRequestStart(info)
        val startTime = currentTimeMillis()
        // An observe network pass counts every GET execute (basecamp-sdk SPEC
        // §13 "Reactive reads"), so a failed or cancelled one leaves its
        // emission fresh: a read may catch either and fall back to something else.
        val recorder = if (request.method == HttpMethod.Get) currentCoroutineContext()[ObserveRecorder] else null
        // Cancellation ends the request too: start and end pair once.
        fun cancelled(e: CancellationException): Nothing {
            recorder?.record(revalidated = false)
            hooks.safeOnRequestEnd(
                info,
                RequestResult(statusCode = 0, duration = (currentTimeMillis() - startTime).millisToDuration(), error = e),
            )
            throw e
        }

        val outcome: Any = try {
            // Detached: a client the executor uses inside execute records
            // nothing into this pass. runCatching inside: an exception crossing
            // withContext's boundary can be replaced by a stack-trace-recovered
            // copy, and the mapping below must see the executor's own instance.
            withContext(ObserveRecorder.Detached) { runCatching { executor.execute(request) } }.getOrThrow().let { response ->
                // A 1xx is an interim answer the executor's stack should have
                // consumed, and a number outside 100 to 599 is no HTTP status:
                // either is the executor's defect, refused before any mapping.
                val finalUrl = response.url
                when {
                    response.status !in 200..599 -> FizzyException.Usage(
                        "The request executor returned status ${response.status}; " +
                            "an executor returns the final response's status, 200 to 599",
                    )
                    // A final URL is where the response came from, an absolute
                    // URL; empty means none.
                    !finalUrl.isNullOrEmpty() && parseAbsoluteUrl(finalUrl) == null -> FizzyException.Usage(
                        "The request executor returned a final URL that is not an absolute URL",
                    )
                    else -> response
                }
            }
        } catch (e: TimeoutCancellationException) {
            // A withTimeout inside the executor that escaped it: the executor
            // gave up waiting, the caller did not cancel. The caller's own
            // withTimeout leaves this coroutine inactive, and propagates.
            if (currentCoroutineContext().isActive) {
                FizzyException.Network(EXECUTOR_TIMED_OUT, cause = e)
            } else {
                cancelled(e)
            }
        } catch (e: CancellationException) {
            cancelled(e)
        } catch (e: ExecutorException.CacheMiss) {
            FizzyException.CacheMiss(
                FizzyException.truncateMessage(e.message ?: "Nothing is cached for this request"),
                cause = e,
            )
        } catch (e: ExecutorException.Timeout) {
            FizzyException.Network(EXECUTOR_TIMED_OUT, cause = e)
        } catch (e: Throwable) {
            // A FizzyException passes as itself (an app executor wrapping
            // DefaultExecutor); anything else is the app's own failure, passed
            // as the instance it threw: no network wrapping, no projection.
            // Throwable, not Exception: an Error (a selectively implemented
            // executor's NotImplementedError) still ends the request hook it
            // started. Cancellation is caught above and keeps its own path.
            e
        }
        val duration = (currentTimeMillis() - startTime).millisToDuration()
        if (outcome is Throwable) {
            recorder?.record(revalidated = false)
            hooks.safeOnRequestEnd(info, RequestResult(statusCode = 0, duration = duration, error = outcome))
            throw outcome
        }
        val response = outcome as ExecutorResponse
        // basecamp-sdk SPEC §13 "Revalidated responses": the executor's
        // notModified counts on a GET answered 2xx only; a 304 returned as the
        // status is still api_error, whatever the flag says.
        val revalidated = request.method == HttpMethod.Get && response.status in 200..299 && response.notModified
        // Read before anything maps the response, whatever its status. A 2xx
        // the executor revalidated is a 304 answered with a stored response's
        // headers: it withdraws no key support. The flag counts as above, so
        // a write's 2xx withdraws support whatever the executor set.
        observeResponse(
            request.headers,
            response.url?.takeIf { it.isNotEmpty() } ?: request.url, response.status, response.headers,
            cacheOnly = request.requestOptions.cachePolicyFor(request.method) == CachePolicy.CacheOnly,
            revalidated = revalidated,
        )
        recorder?.record(revalidated)
        hooks.safeOnRequestEnd(info, RequestResult(statusCode = response.status, duration = duration, fromCache = revalidated))
        return materialize(request, response, sentKey)
    }

    /**
     * Wraps an [ExecutorResponse] as the [HttpResponse] the service layer
     * reads, through [httpClient] — here a materializer whose engine sends
     * nothing and returns the stashed response. Its request carries the URL the
     * response came from ([ExecutorResponse.url] when the executor followed a
     * redirect: a walk resolves and validates next links against it) and the
     * headers the SDK built, so the status mapper can read Cache-Control.
     */
    private suspend fun materialize(request: ExecutorRequest, response: ExecutorResponse, sentKey: String?): HttpResponse =
        httpClient.request(response.url?.takeIf { it.isNotEmpty() } ?: request.url) {
            method = request.method
            sentKey?.let { attributes.put(SENT_IDEMPOTENCY_KEY, it) }
            request.headers.forEach { name, values ->
                // The framing headers describe a body this request does not carry.
                if (MATERIALIZER_DROPPED_HEADERS.none { it.equals(name, ignoreCase = true) }) {
                    headers.appendAll(name, values)
                }
            }
            attributes.put(MaterializedResponseKey, response)
        }

    /**
     * [DefaultExecutor]: today's stack for one [ExecutorRequest] — auth, retry
     * (honouring [ExecutorRequest.idempotent] and its policy), redirects on the
     * API origin only, caller values and configure, the Ktor client beneath —
     * returning the final response read whole.
     */
    internal suspend fun executeOnStack(request: ExecutorRequest): ExecutorResponse {
        requireSameOrigin(request.url)
        // A hand-built request with no policy gets the operation's declared one.
        val policy = if (request.retryPolicy === RetryPolicy.OPERATION_DEFAULT) {
            retryPolicyFor(Metadata.operations[request.operation.operation]?.retry, request.idempotent)
        } else {
            request.retryPolicy
        }
        // A GET whose options carry a cache policy and whose headers carry no
        // Cache-Control (hand-built, or a wrapper that changed the policy and
        // dropped the directive) is sent with the policy's directive; one the
        // request carries wins (basecamp-sdk SPEC §13).
        val directive = cacheControlFor(request.requestOptions.cachePolicyFor(request.method))
            ?.takeIf { request.headers.names().none { it.equals(HttpHeaders.CacheControl, ignoreCase = true) } }
        // A keyed create its client judged honoured (README, "Idempotency
        // keys", "Retry") is resent after a lost response, as on the client's
        // own stack; the client above probes and reads support, not this one.
        val resendLost = request.idempotent && request.method == HttpMethod.Post &&
            Metadata.operations[request.operation.operation]?.idempotent == false &&
            request.headers.names().any { it.equals(IdempotencyKeys.HEADER, ignoreCase = true) }
        val response = requestRetrying(
            request.method, request.url, 1, request.operation.operation, request.idempotent, policy,
            resendLost = resendLost,
        ) { sendOnStack(request, directive) }
        // A 504 is returned as it came, whatever directive went out: the
        // client that built the request classifies it from the request it
        // built, and a wrapper that rewrites Cache-Control owns the
        // classification of what it sent.
        return ExecutorResponse(
            status = response.status.value,
            headers = response.headers,
            body = response.readRawBytes(),
            url = response.request.url.toString().takeIf { it != request.url },
        )
    }

    /**
     * One attempt of [request] on the Ktor client, in the stack's order:
     * authentication, the request's headers, the body, then the caller's
     * values and configure. Each same-origin redirect hop is built afresh.
     */
    private suspend fun sendOnStack(request: ExecutorRequest, directive: String?): HttpResponse =
        followOnOrigin(request.method, request.url) { target ->
            try {
                httpClient.request(target) {
                    this.method = request.method
                    // A request that skips auth (a MagicLinkFlow's) gets no
                    // strategy credential on any attempt or hop, so its own
                    // Cookie, if any, is the only one sent.
                    if (!request.skipAuth) authenticate(this)
                    // A credential the auth strategy set (Authorization, Cookie)
                    // wins over a same-named one the request carries (a hand-built
                    // or wrapper's credential), as on the SDK's own path, where a
                    // caller can't send one. Any other header the request carries,
                    // Accept and User-Agent included, replaces the strategy's on
                    // every attempt and hop: the request describes itself, and the
                    // SDK's own path applies the caller's headers after auth (SPEC
                    // §13 "Order on each request").
                    // Transport headers (framing, routing) are the transport's,
                    // whatever the request carries.
                    val strategyCredentials = headers.names().filter { set ->
                        RequestOptions.CREDENTIAL_HEADERS.any { it.equals(set, ignoreCase = true) }
                    }
                    request.headers.forEach { name, values ->
                        // The body's own content type is set with it below, and
                        // Ktor sends it over any the strategy set; the request's
                        // Content-Type header is never replayed.
                        if (!name.equals(HttpHeaders.ContentType, ignoreCase = true) &&
                            strategyCredentials.none { it.equals(name, ignoreCase = true) } &&
                            RequestOptions.TRANSPORT_HEADERS.none { it.equals(name, ignoreCase = true) }
                        ) {
                            headers.remove(name)
                            headers.appendAll(name, values)
                        }
                    }
                    directive?.let { headers[HttpHeaders.CacheControl] = it }
                    request.body?.let { setRequestBody(this, it) }
                    // The caller's headers already sit in request.headers, as the
                    // executor (or a wrapper of it) left them: applying them again
                    // would undo a wrapper's replacement. Values and configure only.
                    applyRequestOptions(this, request.requestOptions, applyHeaders = false)
                }
            } catch (e: ResponseException) {
                e.response
            }
        }

    /**
     * Sets [body] on [builder]: bytes as they are, a file or stream as a
     * streaming body opened when the engine writes it (so once per attempt),
     * with Ktor's upload progress forwarded to [RequestBody.onProgress].
     */
    private fun setRequestBody(builder: HttpRequestBuilder, body: RequestBody) {
        // A content type that does not parse is the caller's, refused as usage:
        // raised inside the attempt it would read as a network error.
        val contentType = try {
            ContentType.parse(body.contentType)
        } catch (e: Exception) {
            throw FizzyException.Usage(
                "Request body content type does not parse: " + FizzyException.truncateMessage(body.contentType),
            )
        }
        when (val source = body.source) {
            is RequestBody.Source.Bytes -> builder.setBody(ByteArrayContent(source.bytes, contentType))
            else -> builder.setBody(object : OutgoingContent.WriteChannelContent() {
                override val contentType: ContentType = contentType
                override val contentLength: Long? = body.length
                override suspend fun writeTo(channel: ByteWriteChannel) {
                    body.open().copyTo(channel)
                }
            })
        }
        body.onProgress?.let { report -> builder.onUpload { sent, total -> report(sent, total) } }
    }

    // ------------------------------------------------------------------
    // Read-your-writes tokens and idempotency keys (README, "Read-your-writes
    // tokens" and "Idempotency keys")
    // ------------------------------------------------------------------

    /** The operation a request belongs to: its [OperationInfo]'s, else the name the call passed. */
    private fun operationNameOf(operation: OperationInfo?, operationName: String?): String? =
        operation?.operation?.takeIf { it.isNotEmpty() } ?: operationName

    /**
     * The call's keyed state (README, "Idempotency keys"): for a POST of a
     * generated operation that is not idempotent, the key the SDK mints now,
     * once per call, unless the caller passed their own (theirs, validated up
     * front, is sent as given). Null for every other request.
     */
    private fun keyedCallFor(method: HttpMethod, operation: String?, requestOptions: RequestOptions): KeyedCall? {
        if (method != HttpMethod.Post || operation?.let { Metadata.operations[it] }?.idempotent != false) return null
        val callerKey = IdempotencyKeys.callerKey(requestOptions.headers)
        return KeyedCall(mintedKey = if (callerKey == null) IdempotencyKeys.mint() else null, callerKey = callerKey)
    }

    /**
     * Sets the call's minted key on an attempt, before the caller's headers,
     * and records the key the attempt sends for the error it may map to.
     */
    private fun setIdempotencyKey(builder: HttpRequestBuilder, keyed: KeyedCall?) {
        if (keyed == null || keyed.resent) return
        keyed.mintedKey?.let { builder.header(IdempotencyKeys.HEADER, it) }
        keyed.sentKey?.let { builder.attributes.put(SENT_IDEMPOTENCY_KEY, it) }
    }

    /**
     * Hands a call's request to the app's executor once, as [build] makes it
     * with the call's minted key; and, when the server refuses that key with a
     * 400 `idempotency_unsupported`, the same request without it, once more
     * (README, "Idempotency keys", "Refusals"). An error either fails with
     * names the key the request sent.
     */
    private suspend fun executeKeyed(keyed: KeyedCall?, build: (String?) -> ExecutorRequest): HttpResponse {
        val first = executeNaming(build(keyed?.mintedKey), keyed?.sentKey)
        if (keyed?.mintedKey == null || first.status.value != 400 ||
            IdempotencyKeys.errorCode(bodyTextOrNull(first)) != IdempotencyKeys.UNSUPPORTED
        ) {
            return first
        }
        keyed.resent = true
        return executeNaming(build(null), null)
    }

    private suspend fun executeNaming(request: ExecutorRequest, sentKey: String?): HttpResponse = try {
        executeOnce(request, sentKey = sentKey)
    } catch (e: FizzyException) {
        if (sentKey == null || e.idempotencyKey != null) throw e
        // A keyed create's network error is not retryable: resent blind, it
        // can create twice.
        throw (if (e is FizzyException.Network && e.retryable) {
            FizzyException.Network(e.message ?: "Network error", e.hint, e.cause ?: e, retryable = false)
        } else {
            e
        }).also { it.idempotencyKey = sentKey }
    }

    /**
     * Fails a keyed create the server refused with an outcome it cannot know
     * (README, "Idempotency keys", "Refusals"): a 409
     * `idempotency_outcome_unknown` or `idempotency_unreplayable`, or a 410
     * `idempotency_key_expired`.
     */
    private suspend fun refuseOutcomeUnknown(response: HttpResponse) {
        val key = response.request.attributes.getOrNull(SENT_IDEMPOTENCY_KEY) ?: return
        val status = response.status.value
        if (status != 409 && status != 410) return
        val body = bodyTextOrNull(response)
        if (!IdempotencyKeys.isOutcomeUnknown(status, IdempotencyKeys.errorCode(body))) return
        val message = body?.let {
            runCatching {
                ((json.parseToJsonElement(it) as? kotlinx.serialization.json.JsonObject)?.get("error")
                    as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { p -> p.isString }?.content
            }.getOrNull()
        }?.takeIf { it.isNotBlank() }
        throw OutcomeUnknownException(
            idempotencyKey = key,
            httpStatus = status,
            message = FizzyException.truncateMessage(message ?: OutcomeUnknownException.DEFAULT_MESSAGE),
            requestId = response.headers["X-Request-Id"],
        )
    }

    /**
     * README, "Idempotency keys", "Probe on ambiguity": a keyed create's
     * response was lost (a network error once the request may have been sent;
     * never a status, which is an answer), while its origin's support is
     * unknown. One `GetMyIdentity`, through the generated method and this
     * stack, single attempt, carrying no `Fresh-After`, none of the call's
     * options and no key; only its headers count (support), and its body,
     * status and any failure are discarded. At most once per call, never
     * while support is known, never under an app executor.
     */
    private suspend fun probeSupport(keyed: KeyedCall, canResend: Boolean) {
        if (keyed.probed || keyed.resent || executor != null || !idempotency.unknown) return
        // Only when the resend could follow: the client retries at all, with
        // an attempt left, and would resend this kind of failure on an
        // honoured origin, which excludes HttpTimeout's request timeout. The
        // call's own time is spent only when its coroutine is no longer
        // active: the caller cancelled it, or a withTimeout over the whole
        // call expired.
        if (!config.enableRetry || !canResend) return
        if (!currentCoroutineContext().isActive) return
        val send = probe ?: return
        keyed.probed = true
        try {
            withContext(ProbeMarker()) { send() }
        } catch (e: CancellationException) {
            if (!currentCoroutineContext().isActive) throw e
        } catch (_: Exception) {
            // Discarded: only what its response said about support counts.
        }
    }

    private suspend fun bodyTextOrNull(response: HttpResponse): String? = try {
        response.bodyAsText()
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        null
    }

    /**
     * Sets a GET's or HEAD's `Fresh-After` to the jar's live tokens, and
     * `Cache-Control: no-cache` unless the SDK set one of its own (README,
     * "Read-your-writes tokens"), through [set]. Nothing on a cache-only read,
     * under [FreshnessMode.Omit], or with no live token.
     */
    internal fun attachFreshAfter(
        method: HttpMethod,
        requestOptions: RequestOptions,
        hasCacheControl: Boolean = method == HttpMethod.Get && cacheControlFor(requestOptions.cachePolicy) != null,
        set: (String, String) -> Unit,
    ) {
        val reads = (method == HttpMethod.Get || method == HttpMethod.Head) &&
            requestOptions.cachePolicyFor(method) != CachePolicy.CacheOnly &&
            requestOptions.freshness != FreshnessMode.Omit
        val tokens = if (reads) freshAfter.sendable() else emptyList()
        if (tokens.isNotEmpty()) {
            set(FreshAfterJar.FRESH_AFTER, tokens.joinToString(FreshAfterJar.SEPARATOR))
            if (!hasCacheControl) set(HttpHeaders.CacheControl, "no-cache")
        }
    }

    /**
     * Reads what a wire response tells the client, before anything maps it or
     * the store settles it, whatever its status: what it says about its
     * origin's `Idempotency-Key` support; its `Fresh-After` token, captured
     * into the jar. No `Freshness` answer drops a token: tokens leave by
     * expiry, the cap or `clear()`. Only support from the probe ([supportOnly]). Nothing
     * from a cache-only read (its answer came from a store) or from a response
     * off the API origin.
     */
    internal fun observeResponse(
        sent: Headers,
        responseUrl: String,
        status: Int,
        received: Headers,
        cacheOnly: Boolean,
        revalidated: Boolean = false,
        supportOnly: Boolean = false,
    ) {
        // Only a response to a request on the API origin, judged by the URL
        // that response answered (a redirect's last hop), the origin tokens
        // are sent to. No localhost carve-out: a second loopback port is
        // another origin.
        val origin = isSameOrigin(responseUrl, config.baseUrl)
        if (origin && !cacheOnly && !carriesOnlyIfCached(sent)) {
            idempotency.observe(status, received, revalidated)
            if (supportOnly) return
            FreshAfterJar.tokenOf(received)?.let { freshAfter.capture(it) }
        }
    }

    /**
     * [FreshnessMode.Require] (README, "Read-your-writes tokens"): a GET or
     * HEAD whose response maps to success fails unless the server answered
     * `Freshness: fresh`; a cache-only read always does, and so does an answer
     * the ETag store gave. Never resent. An error status passes, to surface
     * as itself.
     */
    internal fun requireFresh(method: HttpMethod, requestOptions: RequestOptions, response: HttpResponse) {
        if ((method == HttpMethod.Get || method == HttpMethod.Head) &&
            requestOptions.freshness == FreshnessMode.Require &&
            response.status.isSuccess()
        ) {
            // A cache-only read, or an answer from off the API origin (a read
            // redirected elsewhere; materialize requests an executor's
            // answered URL), is unknown whatever it says. A stored answer
            // (a revalidated 304's stored 200) carries the 304's headers, and
            // a fresh 304 validates the entry, so its Freshness is the
            // server's own word on this read.
            val freshness = if (requestOptions.cachePolicyFor(method) == CachePolicy.CacheOnly ||
                carriesOnlyIfCached(response.request.headers) ||
                !isSameOrigin(response.request.url.toString(), config.baseUrl)
            ) {
                null
            } else {
                FreshAfterJar.freshnessOf(response.headers)
            }
            if (freshness != "fresh") throw NotConfirmedException(freshness ?: "unknown", response.status.value)
        }
    }

    /**
     * Refuses a request off the API origin before it reaches an executor or the
     * stack: an executor authenticates what it is handed, and the stack would
     * attach the credential.
     */
    private fun requireSameOrigin(url: String) {
        if (!isSameOrigin(url, config.baseUrl)) {
            val shown = parseAbsoluteUrl(url)?.let { displayOrigin(url) } ?: "an unparsable URL"
            throw FizzyException.Usage("Refusing to send a request off the Fizzy origin, to $shown")
        }
    }

    /**
     * What a caller's `configure` threw while an attempt was being built. Never
     * escapes the retry entry points, which unwrap it to [cause].
     */
    private class CallerCodeFailure(override val cause: Exception) : Exception(cause)

    companion object {
        private const val EXECUTOR_TIMED_OUT = "Network error: the request executor timed out"

        private const val TOTAL_COUNT = "X-Total-Count"

        /**
         * Every header the auth strategy set on a fresh request, name and value:
         * the identity half of the store's key (basecamp-sdk SPEC §17 "Cache Key").
         * Headers added below the SDK (an app's plugin, its engine) are not
         * seen here, so not keyed.
         */
        /**
         * The `Idempotency-Key` a keyed create's request sent (README,
         * "Idempotency keys"): set only on such a request, so the error its
         * answer maps to names it.
         */
        internal val SENT_IDEMPOTENCY_KEY: AttributeKey<String> = AttributeKey("com.basecamp.fizzy.SentIdempotencyKey")

        /** Marks a response the store answered (a revalidated 304's stored 200). */
        private val StoredAnswerKey: AttributeKey<Boolean> = AttributeKey("com.basecamp.fizzy.StoredAnswer")

        /**
         * Marks a stored answer the origin's 304 confirmed (basecamp-sdk SPEC
         * §13 "Revalidated responses"), what an observe pass counts as not
         * modified. Never set on a redirected answer: [settle] refuses those.
         */
        private val RevalidatedKey: AttributeKey<Boolean> = AttributeKey("com.basecamp.fizzy.Revalidated")

        private fun credentialsOf(headers: Headers): List<Pair<String, String>> =
            headers.entries().flatMap { (name, values) -> values.map { name to it } }

        /** Headers the materialized request leaves off: they describe a body it does not carry. */
        private val MATERIALIZER_DROPPED_HEADERS = listOf(
            HttpHeaders.ContentType, HttpHeaders.ContentLength, HttpHeaders.TransferEncoding, HttpHeaders.Upgrade,
        )

        /** Statuses a Location rides on. */
        val REDIRECT_STATUS_CODES = setOf(301, 302, 303, 307, 308)

        /** Hops followed on the API origin before giving up. */
        const val MAX_REDIRECTS = 10

        /**
         * Removes `.` and `..` segments from a resolved redirect target's path (RFC
         * 3986, section 5.2.4): Ktor 3.6.1's HttpRedirect's, which is private. The
         * root is kept, so `..` cannot climb above it.
         */
        private fun List<String>.removeDotSegments(): List<String> {
            if (none { it == "." || it == ".." }) return this
            val segments = if (firstOrNull() == "") this else listOf("") + this
            val output = ArrayList<String>(segments.size)
            segments.forEachIndexed { index, segment ->
                val isLast = index == segments.lastIndex
                when (segment) {
                    "." -> if (isLast) output.add("")
                    ".." -> {
                        if (output.size > 1) output.removeAt(output.lastIndex)
                        if (isLast) output.add("")
                    }
                    else -> output.add(segment)
                }
            }
            return output
        }

        private fun sameOrigin(a: Url, b: Url): Boolean =
            a.protocol.name.equals(b.protocol.name, ignoreCase = true) &&
                a.host.equals(b.host, ignoreCase = true) &&
                a.port == b.port

        /** Status codes that trigger automatic retry. */
        val RETRYABLE_STATUS_CODES = setOf(429, 500, 503)

        /** HTTP methods that are safe to retry (idempotent). */
        val IDEMPOTENT_METHODS = setOf(HttpMethod.Get, HttpMethod.Put, HttpMethod.Patch, HttpMethod.Delete, HttpMethod.Head)

        /**
         * The attempt budget for one request: the client cap, floored at one so a
         * cap of 0 still sends the request once, and a ceiling on the operation's
         * own budget from the behavior model rather than a value it replaces.
         */
        internal fun computeMaxAttempts(configuredCap: Int, opMaxRetries: Int?): Int =
            minOf(configuredCap.coerceAtLeast(1), opMaxRetries ?: Int.MAX_VALUE)

        private const val MAX_JITTER_MS = 100L

        /** Exponential backoff: base * 2^(attempt-1) + jitter. */
        internal fun calculateBackoffDelay(
            baseDelayMs: Long,
            attempt: Int,
            backoff: RetryPolicy.Backoff = RetryPolicy.Backoff.Exponential,
        ): Long {
            // The policy's curve: exponential doubles the base (as before
            // RetryPolicy existed), linear grows by it each retry, constant keeps it.
            val delay = when (backoff) {
                RetryPolicy.Backoff.Exponential -> baseDelayMs * (1L shl (attempt - 1))
                RetryPolicy.Backoff.Linear -> baseDelayMs * attempt
                RetryPolicy.Backoff.Constant -> baseDelayMs
            }
            val jitter = (kotlin.random.Random.nextLong(MAX_JITTER_MS))
            return delay + jitter
        }
    }
}

/** Safely call onRequestStart, catching hook exceptions. */
private fun FizzyHooks.safeOnRequestStart(info: RequestInfo) {
    runCatching { onRequestStart(info) }
}

/** Safely call onRequestEnd, catching hook exceptions. */
private fun FizzyHooks.safeOnRequestEnd(info: RequestInfo, result: RequestResult) {
    runCatching { onRequestEnd(info, result) }
}

/** Safely call onRetry, catching hook exceptions. */
private fun FizzyHooks.safeOnRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) {
    runCatching { onRetry(info, attempt, error, delayMs) }
}

/** Platform-compatible current time in millis. */
internal expect fun currentTimeMillis(): Long

/** Convert millis to Duration. */
@Suppress("NOTHING_TO_INLINE")
internal inline fun Long.millisToDuration(): kotlin.time.Duration {
    val ms = this
    return with(kotlin.time.Duration) { ms.milliseconds }
}

/**
 * Marks the probe's coroutine (README, "Idempotency keys", "Probe on
 * ambiguity"): its request is sent once and its response read for its
 * origin's key support alone.
 */
internal class ProbeMarker : kotlin.coroutines.AbstractCoroutineContextElement(Key) {
    companion object Key : kotlin.coroutines.CoroutineContext.Key<ProbeMarker>
}
