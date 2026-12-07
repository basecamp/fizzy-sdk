package com.basecamp.fizzy.http

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.Metadata
import io.ktor.client.*
import io.ktor.client.request.*
import io.ktor.client.statement.*
import io.ktor.http.*
import io.ktor.client.plugins.ResponseException
import kotlin.coroutines.cancellation.CancellationException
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
) {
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
    ): HttpResponse = followOnOrigin(method, url) { target ->
        try {
            httpClient.request(target) {
                this.method = method
                authenticate(this)
                header(HttpHeaders.UserAgent, config.userAgent)
                header(HttpHeaders.Accept, "application/json")
                if (body != null) {
                    header(HttpHeaders.ContentType, "application/json")
                    setBody(body)
                }
                applyRequestOptions(this, requestOptions)
            }
        } catch (e: ResponseException) {
            // External HttpClient with expectSuccess=true throws on non-2xx.
            // Return the response so the SDK's error classification runs.
            e.response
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
     * signed) before anything is sent there; it is not retried.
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
    ): HttpResponse {
        val info = RequestInfo(method = method.value, url = url, attempt = attempt)
        hooks.safeOnRequestStart(info)

        val startTime = currentTimeMillis()
        val response: HttpResponse
        try {
            response = request(method, url, body, requestOptions)
        } catch (e: CancellationException) {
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
        }

        val duration = currentTimeMillis() - startTime
        hooks.safeOnRequestEnd(info, RequestResult(
            statusCode = response.status.value,
            duration = duration.millisToDuration(),
        ))

        val status = response.status.value

        // Determine retry eligibility: safe HTTP methods (GET, PUT, PATCH, DELETE, HEAD)
        // are always retryable, and the per-operation `idempotent` flag can upgrade others.
        val opConfig = operationName?.let { Metadata.operations[it] }
        val opRetry = opConfig?.retry
        val isRetryable = method in IDEMPOTENT_METHODS || opConfig?.idempotent == true
        val shouldRetry = config.enableRetry && isRetryable && if (opRetry != null) {
            status in opRetry.retryOn
        } else {
            status in RETRYABLE_STATUS_CODES
        }
        val maxAttempts = computeMaxAttempts(config.maxRetries, opRetry?.maxRetries)
        val baseDelayMs = opRetry?.baseDelayMs ?: config.baseRetryDelay.inWholeMilliseconds

        if (shouldRetry && attempt < maxAttempts) {
            val retryAfter = parseRetryAfter(response.headers["Retry-After"])
            val delayMs = if (status == 429 && retryAfter != null) {
                retryAfter.toLong() * 1000
            } else {
                calculateBackoffDelay(baseDelayMs, attempt)
            }

            hooks.safeOnRetry(info, attempt + 1, FizzyException.Api(
                "HTTP $status", status
            ), delayMs)

            kotlinx.coroutines.delay(delayMs)
            return requestWithRetry(method, url, body, attempt + 1, operationName, requestOptions)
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
    ): HttpResponse {
        val info = RequestInfo(method = method.value, url = url, attempt = attempt)
        hooks.safeOnRequestStart(info)

        val startTime = currentTimeMillis()
        val response: HttpResponse
        try {
            response = requestBinary(method, url, data, contentType, requestOptions)
        } catch (e: CancellationException) {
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
    private fun applyRequestOptions(builder: HttpRequestBuilder, requestOptions: RequestOptions) {
        try {
            requestOptions.applyTo(builder)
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

    /**
     * What a caller's `configure` threw while an attempt was being built. Never
     * escapes the retry entry points, which unwrap it to [cause].
     */
    private class CallerCodeFailure(override val cause: Exception) : Exception(cause)

    companion object {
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
        internal fun calculateBackoffDelay(baseDelayMs: Long, attempt: Int): Long {
            val delay = baseDelayMs * (1L shl (attempt - 1))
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
