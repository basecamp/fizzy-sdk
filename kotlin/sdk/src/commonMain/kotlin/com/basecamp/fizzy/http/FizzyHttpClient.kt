package com.basecamp.fizzy.http

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.Metadata
import io.ktor.client.*
import io.ktor.client.call.save
import io.ktor.client.request.*
import io.ktor.client.statement.*
import io.ktor.http.*
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.plugins.HttpTimeoutConfig
import io.ktor.client.plugins.ResponseException
import io.ktor.client.plugins.onUpload
import io.ktor.client.plugins.pluginOrNull
import io.ktor.client.plugins.timeout
import io.ktor.http.content.ByteArrayContent
import io.ktor.util.AttributeKey
import io.ktor.http.content.OutgoingContent
import io.ktor.utils.io.ByteWriteChannel
import io.ktor.utils.io.copyTo
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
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
    ): HttpResponse {
        // Hops of this attempt so far: a chain is redirected from its second
        // hop on, even one that comes back to the requested URL (A -> B -> A).
        var hop = 0
        return followOnOrigin(method, url) { target ->
            val firstHop = hop++ == 0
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
                    applyRequestOptions(this, requestOptions)
                }.execute { response ->
                    if (store != null && response.status.value in ETagCache.EVICTING_STATUSES) {
                        store.key?.let { store.cache.remove(it) }
                    }
                    response.call.save().response
                }
            } catch (e: ResponseException) {
                // External HttpClient with expectSuccess=true throws on non-2xx.
                // Return the response so the SDK's error classification runs.
                e.response
            }
        }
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
        if (executor != null) {
            return executeOnce(buildExecutorRequest(
                operation, operationName, method, url,
                body?.let { RequestBody.bytes(it.encodeToByteArray(), "application/json") },
                requestOptions,
            ))
        }
        if (method != HttpMethod.Get) {
            return requestRetrying(method, url, attempt, operationName) { request(method, url, body, requestOptions) }
        }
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
        when {
            status == 304 && entry != null && response.request.headers[HttpHeaders.IfNoneMatch] == entry.etag -> {
                val merged = ETagCache.Entry(
                    etag = response.headers[HttpHeaders.ETag]?.takeIf { it.isNotEmpty() } ?: entry.etag,
                    body = entry.body,
                    link = linkHeaderValue(response.headers) ?: entry.link,
                    totalCount = response.headers[TOTAL_COUNT] ?: entry.totalCount,
                    url = finalUrl,
                )
                if (merged.etag != entry.etag || merged.link != entry.link ||
                    merged.totalCount != entry.totalCount || merged.url != entry.url
                ) {
                    cache.revalidate(key, entry, merged)
                }
                return stored(merged, response.headers, finalUrl, revalidated = true)
            }
            status in ETagCache.EVICTING_STATUSES -> cache.remove(key)
            status in 200..299 -> response.headers[HttpHeaders.ETag]?.takeIf { it.isNotEmpty() }?.let { etag ->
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
     */
    private suspend fun requestRetrying(
        method: HttpMethod,
        url: String,
        attempt: Int,
        operationName: String?,
        idempotentOverride: Boolean? = null,
        policy: RetryPolicy? = null,
        send: suspend () -> HttpResponse,
    ): HttpResponse {
        val info = RequestInfo(method = method.value, url = url, attempt = attempt)
        hooks.safeOnRequestStart(info)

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
            fromCache = response.request.attributes.contains(StoredAnswerKey),
        ))

        val status = response.status.value

        // Determine retry eligibility: safe HTTP methods (GET, PUT, PATCH, DELETE, HEAD)
        // are always retryable, and the per-operation `idempotent` flag can upgrade others.
        val opConfig = operationName?.let { Metadata.operations[it] }
        val opRetry = opConfig?.retry
        val isRetryable = idempotentOverride ?: (method in IDEMPOTENT_METHODS || opConfig?.idempotent == true)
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
        val shouldRetry = config.enableRetry && isRetryable && !cacheMiss && !unfollowedWriteRedirect && status in retryOn
        val maxAttempts = policy?.maxAttempts ?: computeMaxAttempts(config.maxRetries, opRetry?.maxRetries)
        val baseDelayMs = policy?.baseDelayMs ?: opRetry?.baseDelayMs ?: config.baseRetryDelay.inWholeMilliseconds
        val backoff = policy?.backoff ?: RetryPolicy.Backoff.from(opRetry?.backoff)

        if (shouldRetry && attempt < maxAttempts) {
            val retryAfter = parseRetryAfter(response.headers["Retry-After"])
            val delayMs = if (status == 429 && retryAfter != null) {
                retryAfter.toLong() * 1000
            } else {
                calculateBackoffDelay(baseDelayMs, attempt, backoff)
            }

            hooks.safeOnRetry(info, attempt + 1, FizzyException.Api(
                "HTTP $status", status
            ), delayMs)

            kotlinx.coroutines.delay(delayMs)
            return requestRetrying(method, url, attempt + 1, operationName, idempotentOverride, policy, send)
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
            for ((name, value) in requestOptions.headers) {
                names().filter { it.equals(name, ignoreCase = true) }.forEach { remove(it) }
                set(name, value)
            }
        }.build()
        val idempotent = method in IDEMPOTENT_METHODS || opConfig?.idempotent == true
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
    internal suspend fun executeOnce(request: ExecutorRequest, hookUrl: String = request.url): HttpResponse {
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

        val info = RequestInfo(method = request.method.value, url = hookUrl, attempt = 1)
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
        recorder?.record(revalidated)
        hooks.safeOnRequestEnd(info, RequestResult(statusCode = response.status, duration = duration, fromCache = revalidated))
        return materialize(request, response)
    }

    /**
     * Wraps an [ExecutorResponse] as the [HttpResponse] the service layer
     * reads, through [httpClient] — here a materializer whose engine sends
     * nothing and returns the stashed response. Its request carries the URL the
     * response came from ([ExecutorResponse.url] when the executor followed a
     * redirect: a walk resolves and validates next links against it) and the
     * headers the SDK built, so the status mapper can read Cache-Control.
     */
    private suspend fun materialize(request: ExecutorRequest, response: ExecutorResponse): HttpResponse =
        httpClient.request(response.url?.takeIf { it.isNotEmpty() } ?: request.url) {
            method = request.method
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
        // Refused rather than sent as an API GET, which would follow a
        // same-origin redirect to the Disk service with the credential on.
        if (request.isDownloadHop) {
            throw FizzyException.Usage(
                "The default executor sends no downloads",
                hint = "Download on a client with no executor, or send the UploadsDownload operation from an executor of your own",
            )
        }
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
        val response = requestRetrying(
            request.method, request.url, 1, request.operation.operation, request.idempotent, policy,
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
    // A download's hop 1 (README "Downloads", Downloads.kt)
    // ------------------------------------------------------------------

    /**
     * Hop 1's retry policy: network errors and [DOWNLOAD_RETRY_ON], never 500,
     * under the client's attempt cap (floored at one; one attempt when retry is
     * off) and base delay, exponential.
     */
    internal fun downloadRetryPolicy(): RetryPolicy = RetryPolicy(
        maxAttempts = if (config.enableRetry) config.maxRetries.coerceAtLeast(1) else 1,
        retryOn = DOWNLOAD_RETRY_ON,
        baseDelayMs = config.baseRetryDelay.inWholeMilliseconds,
        backoff = RetryPolicy.Backoff.Exponential,
    )

    /**
     * Hop 1, as [downloadHop] sends it and an app executor receives it: one GET
     * carrying the User-Agent alone (no Accept, no cache directive, no caller
     * headers), under [downloadRetryPolicy]. Its operation says what it is
     * ([isDownloadHop]).
     */
    internal fun downloadRequest(url: String): ExecutorRequest = ExecutorRequest(
        operation = DOWNLOAD_OPERATION,
        method = HttpMethod.Get,
        url = url,
        headers = headersOf(HttpHeaders.UserAgent, config.userAgent),
        body = null,
        idempotent = true,
        requestOptions = RequestOptions.Default,
        retryPolicy = downloadRetryPolicy(),
    )

    /**
     * Sends [request], a download's hop 1, on the SDK's own stack and returns
     * its final answer held open: a redirect, a 2xx (its body the file), or a
     * status no resend changed. The caller closes it. For a client with no
     * executor alone: [DefaultExecutor] sends no downloads.
     *
     * Each attempt is one GET with the auth strategy's credential and the
     * request's User-Agent: no Accept ([DownloadHopHeaders]), no caller
     * options, no ETag store, and no redirect followed, on the origin or off
     * it. A network error, or a status in the request's policy, is resent
     * while attempts remain, after the Retry-After (whole seconds, at any
     * status in the set) or the backoff. Whatever the auth strategy throws
     * passes as itself, and is not resent. A [FizzyException] the engine or a
     * plugin throws keeps its own kind, and is resent only when it says a
     * resend can help (never for a status outside the policy).
     *
     * The client's timeout bounds each attempt until its answer's headers have
     * come and, for anything but a 2xx, until it is closed: a 2xx's body is the
     * caller's to read for as long as it takes, so the per-request timeouts of
     * an installed HttpTimeout are lifted. Request hooks, and every error, see
     * the URL as its origin alone.
     */
    internal suspend fun downloadHop(request: ExecutorRequest): HeldResponse {
        val origin = displayOrigin(request.url)
        val policy = request.retryPolicy
        val maxAttempts = policy.maxAttempts
        val headerTimeout = config.timeout.takeIf { it.isFinite() && it.isPositive() }
        var attempt = 1
        while (true) {
            val info = RequestInfo(method = HttpMethod.Get.value, url = origin, attempt = attempt)
            hooks.safeOnRequestStart(info)
            val startTime = currentTimeMillis()
            fun ended(statusCode: Int, error: Throwable?) = hooks.safeOnRequestEnd(info, RequestResult(
                statusCode = statusCode,
                duration = (currentTimeMillis() - startTime).millisToDuration(),
                error = error,
            ))

            val statement = try {
                httpClient.prepareRequest {
                    signedUrl(request.url)
                    method = HttpMethod.Get
                    attributes.put(DownloadHopAttribute, Unit)
                    authenticate(this)
                    // After auth, as on every request: the User-Agent is the client's.
                    request.headers[HttpHeaders.UserAgent]?.let { headers[HttpHeaders.UserAgent] = it }
                    if (httpClient.pluginOrNull(HttpTimeout) != null) {
                        timeout {
                            requestTimeoutMillis = HttpTimeoutConfig.INFINITE_TIMEOUT_MS
                            socketTimeoutMillis = HttpTimeoutConfig.INFINITE_TIMEOUT_MS
                        }
                    }
                }
            } catch (e: Throwable) {
                // The auth strategy's own failure: the caller's, never resent.
                ended(0, e)
                throw e
            }

            val fired = WatchFired()
            var failure: FizzyException? = null
            val held: HeldResponse? = try {
                holdOpen(
                    statement,
                    watch = headerTimeout?.let { limit -> { delay(limit) } },
                    fired = fired,
                    // Disarmed once a 2xx's headers have come: its body is the file.
                    onHeaders = { response -> !response.status.isSuccess() },
                )
            } catch (e: ResponseException) {
                // A caller's HttpClient whose validator throws on a status: the response, as on every API request.
                HeldResponse.whole(e.response)
            } catch (e: Throwable) {
                if (!currentCoroutineContext().isActive) {
                    ended(0, e)
                    throw e
                }
                if (e !is Exception) {
                    ended(0, e)
                    throw e
                }
                // The transport's rendering can carry the URL (Ktor's timeouts
                // quote it): a fixed message naming the origin alone, no cause.
                failure = when {
                    fired.fired ->
                        FizzyException.Network("Network timeout", hint = "The download request to $origin timed out")
                    // The SDK's own kind of error, from an engine or a plugin of
                    // the app's: its verdict stands. A Network's cause is the
                    // transport's, URL and all, so it goes without.
                    e is FizzyException.Network ->
                        FizzyException.Network(e.message ?: "Network error", hint = e.hint)
                    e is FizzyException -> e
                    else -> FizzyException.Network(
                        "Network error",
                        hint = "The download request to $origin failed in transit (${e::class.simpleName ?: "transport error"})",
                    )
                }
                null
            }

            if (held == null) {
                val error = failure!!
                ended(0, error)
                val resendable = error.retryable && (error.httpStatus == null || error.httpStatus in policy.retryOn)
                if (!resendable || attempt >= maxAttempts) throw error.neverResent500()
                val delayMs = (error as? FizzyException.RateLimit)?.retryAfterSeconds?.takeIf { it >= 0 }?.let { it * 1000L }
                    ?: calculateBackoffDelay(policy.baseDelayMs, attempt, policy.backoff)
                hooks.safeOnRetry(info, attempt + 1, error, delayMs)
                delay(delayMs)
                attempt++
                continue
            }

            val status = held.response.status.value
            ended(status, null)
            if (status !in policy.retryOn || attempt >= maxAttempts) return held
            val retryAfterMs = held.response.headers[HttpHeaders.RetryAfter]?.trim()?.toLongOrNull()
                ?.takeIf { it >= 0 }?.let { it * 1000 }
            held.close()
            val delayMs = retryAfterMs ?: calculateBackoffDelay(policy.baseDelayMs, attempt, policy.backoff)
            hooks.safeOnRetry(info, attempt + 1, FizzyException.Api("HTTP $status", status), delayMs)
            delay(delayMs)
            attempt++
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
        /** What a download's hop 1 resends, besides a network error. Never 500. */
        val DOWNLOAD_RETRY_ON: Set<Int> = setOf(429, 502, 503, 504)

        /** A download's hop 1 as an [ExecutorRequest] names it. */
        val DOWNLOAD_OPERATION = OperationInfo(service = "Uploads", operation = "UploadsDownload", resourceType = "upload", isMutation = false)

        private const val EXECUTOR_TIMED_OUT = "Network error: the request executor timed out"

        private const val TOTAL_COUNT = "X-Total-Count"

        /**
         * Every header the auth strategy set on a fresh request, name and value:
         * the identity half of the store's key (basecamp-sdk SPEC §17 "Cache Key").
         * Headers added below the SDK (an app's plugin, its engine) are not
         * seen here, so not keyed.
         */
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

/**
 * Whether this is a download's hop 1, by what the request says it is, as
 * basecamp-sdk's does: a wrapper that rebuilds it keeps it one, and an SDK call
 * made from inside an executor is not taken for one. [DefaultExecutor] refuses
 * it.
 */
internal val ExecutorRequest.isDownloadHop: Boolean
    get() = operation.operation == FizzyHttpClient.DOWNLOAD_OPERATION.operation && method == HttpMethod.Get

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
