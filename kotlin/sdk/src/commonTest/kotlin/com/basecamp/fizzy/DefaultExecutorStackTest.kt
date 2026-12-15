package com.basecamp.fizzy

import com.basecamp.fizzy.auth.CookieAuth
import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.http.FizzyHttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.client.plugins.HttpRequestTimeoutException
import io.ktor.client.request.HttpRequestBuilder
import io.ktor.client.request.header
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.encodedPath
import io.ktor.http.headersOf
import io.ktor.utils.io.ByteReadChannel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlin.coroutines.cancellation.CancellationException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

/**
 * The default stack under an [ExecutorRequest] it is handed: the request's
 * retry policy and backoff curve, the only-if-cached guard, the auth
 * strategy's headers, a body's content type, and the origin it may reach.
 * Ported from basecamp-sdk's Kotlin DefaultExecutorStackTest; Fizzy retries
 * no transport failure, so the curve is shown on status retries only.
 */
class DefaultExecutorStackTest {

    private val base = "https://fizzy.do"
    private val json = headersOf(HttpHeaders.ContentType, "application/json")

    private class Seen : FizzyHooks {
        val retries = mutableListOf<Long>()
        override fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) { retries += delayMs }
    }

    private fun stack(
        seen: Seen = Seen(),
        sent: MutableList<HttpRequestData> = mutableListOf(),
        block: FizzyClientBuilder.() -> Unit = { accessToken("t") },
        answer: MockRequestHandleScope.(Int) -> HttpResponseData,
    ) = DefaultExecutor {
        block()
        baseUrl = base
        hooks = seen
        engine = MockEngine { req ->
            sent += req
            answer(sent.size)
        }
    }

    private fun request(
        path: String = "/12345/boards.json",
        method: HttpMethod = HttpMethod.Get,
        headers: Headers = Headers.Empty,
        body: RequestBody? = null,
        policy: RetryPolicy = RetryPolicy.OPERATION_DEFAULT,
        url: String = "$base$path",
        options: RequestOptions = RequestOptions.Default,
    ) = ExecutorRequest(
        OperationInfo(service = "Boards", operation = "ListBoards", resourceType = "board", isMutation = false),
        method, url, headers, body, true, options, policy,
    )

    // -- The request's retry policy and backoff curve --

    private suspend fun delaysUnder(backoff: RetryPolicy.Backoff): List<Long> {
        val seen = Seen()
        stack(seen) { n -> if (n == 4) respond("[]", HttpStatusCode.OK, json) else respond("", HttpStatusCode.ServiceUnavailable, json) }
            .use { it.execute(request(policy = RetryPolicy(4, setOf(503), 1000, backoff))) }
        return seen.retries
    }

    @Test
    fun theDefaultExecutorBacksOffOnTheRequestsCurve() = runTest {
        val constant = delaysUnder(RetryPolicy.Backoff.Constant)
        assertEquals(3, constant.size)
        assertTrue(constant.all { it in 1000L..1100L }, "constant: $constant")
        assertEquals(listOf(1000L, 2000L, 3000L), delaysUnder(RetryPolicy.Backoff.Linear).map { it / 1000 * 1000 })
        assertEquals(listOf(1000L, 2000L, 4000L), delaysUnder(RetryPolicy.Backoff.Exponential).map { it / 1000 * 1000 })
    }

    @Test
    fun theOperationDefaultResolvesToTheOperationsOwnPolicy() = runTest {
        // ListBoards retries 429, 500 and 503 up to three attempts.
        val sent = mutableListOf<HttpRequestData>()
        val response = stack(sent = sent) { n -> if (n < 3) respond("", HttpStatusCode.ServiceUnavailable, json) else respond("[]", HttpStatusCode.OK, json) }
            .use { it.execute(request()) }
        assertEquals(200, response.status)
        assertEquals(3, sent.size)
    }

    @Test
    fun aNonIdempotentRequestIsSentOnce() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val r = request(policy = RetryPolicy(4, setOf(503), 1, RetryPolicy.Backoff.Constant))
        val post = ExecutorRequest(r.operation, HttpMethod.Post, r.url, r.headers, null, false, r.requestOptions, r.retryPolicy)
        val response = stack(sent = sent) { respond("", HttpStatusCode.ServiceUnavailable, json) }.use { it.execute(post) }
        assertEquals(503, response.status)
        assertEquals(1, sent.size)
    }

    @Test
    fun aRetryAfterPastTheCeilingComesBackUnresent() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val start = testScheduler.currentTime
        val response = stack(sent = sent) { n ->
            if (n == 1) respond("", HttpStatusCode.TooManyRequests, headersOf(HttpHeaders.RetryAfter, "86400")) else respond("[]", HttpStatusCode.OK, json)
        }.use { it.execute(request(policy = RetryPolicy(3, setOf(429), 1, RetryPolicy.Backoff.Constant))) }
        assertEquals(429, response.status)
        assertEquals("86400", response.headers[HttpHeaders.RetryAfter])
        assertEquals(1, sent.size)
        assertEquals(0L, testScheduler.currentTime - start)
    }

    // -- A 504 answering only-if-cached is never resent --

    @Test
    fun a504AnsweringOnlyIfCachedIsSentOnceEvenWhenThePolicyRetries504() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val policy = RetryPolicy(3, setOf(504), 1, RetryPolicy.Backoff.Constant)
        val response = stack(sent = sent) { respond("", HttpStatusCode.GatewayTimeout, json) }.use {
            it.execute(request(headers = headersOf(HttpHeaders.CacheControl, "only-if-cached"), policy = policy))
        }
        assertEquals(504, response.status)
        assertEquals(1, sent.size)
    }

    // -- A policy in the options with no Cache-Control in the headers is sent as its directive --

    private val cacheOnly = RequestOptions.with(CachePolicy.Key, CachePolicy.CacheOnly)
    private val networkOnly = RequestOptions.with(CachePolicy.Key, CachePolicy.NetworkOnly)

    @Test
    fun aCacheOnlyPolicyWithoutItsHeaderIsSentOnlyIfCachedOnceAndThe504Returned() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val policy = RetryPolicy(3, setOf(504), 1, RetryPolicy.Backoff.Constant)
        val response = stack(sent = sent) { respond("", HttpStatusCode.GatewayTimeout, json) }.use {
            it.execute(request(options = cacheOnly, policy = policy))
        }
        assertEquals(504, response.status)
        assertEquals(listOf("only-if-cached"), sent.map { it.headers[HttpHeaders.CacheControl] })
    }

    @Test
    fun aConfigureThatReplacesTheDirectiveIsRetriedAndThe504Returned() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val policy = RetryPolicy(3, setOf(504), 1, RetryPolicy.Backoff.Constant)
        val options = RequestOptions(configure = { headers[HttpHeaders.CacheControl] = "no-cache" })
            .with(CachePolicy.Key, CachePolicy.CacheOnly)
        val response = stack(sent = sent) { respond("", HttpStatusCode.GatewayTimeout, json) }.use {
            it.execute(request(options = options, policy = policy))
        }
        assertEquals(504, response.status)
        assertEquals(listOf("no-cache", "no-cache", "no-cache"), sent.map { it.headers[HttpHeaders.CacheControl] })
    }

    @Test
    fun aNetworkOnlyPolicyWithoutItsHeaderIsSentNoCache() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        stack(sent = sent) { respond("[]", HttpStatusCode.OK, json) }.use { it.execute(request(options = networkOnly)) }
        assertEquals("no-cache", sent.single().headers[HttpHeaders.CacheControl])
    }

    @Test
    fun aCacheControlTheRequestCarriesWinsOverItsPolicy() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val response = stack(sent = sent) { respond("", HttpStatusCode.GatewayTimeout, json) }.use {
            it.execute(request(options = cacheOnly, headers = headersOf(HttpHeaders.CacheControl, "max-age=0"), policy = RetryPolicy(1, setOf(504), 1, RetryPolicy.Backoff.Constant)))
        }
        assertEquals(504, response.status)
        assertEquals(listOf("max-age=0"), sent.single().headers.getAll(HttpHeaders.CacheControl))
    }

    @Test
    fun aWriteWhosePolicyIsCacheOnlyIsSentWithoutADirective() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val r = request(options = cacheOnly)
        val post = ExecutorRequest(r.operation, HttpMethod.Post, r.url, r.headers, null, false, r.requestOptions, r.retryPolicy)
        stack(sent = sent) { respond("{}", HttpStatusCode.OK, json) }.use { it.execute(post) }
        assertNull(sent.single().headers[HttpHeaders.CacheControl])
    }

    @Test
    fun aWrapperThatMakesAReadCacheOnlyOwnsTheClassificationOfItsDirective() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val stack = stack(sent = sent) { respond("", HttpStatusCode.GatewayTimeout, json) }
        val wrapper = object : RequestExecutor {
            override suspend fun execute(request: ExecutorRequest) = stack.execute(ExecutorRequest(
                request.operation, request.method, request.url,
                Headers.build { request.headers.forEach { n, v -> if (!n.equals(HttpHeaders.CacheControl, true)) appendAll(n, v) } },
                request.body, request.idempotent, request.requestOptions.with(CachePolicy.Key, CachePolicy.CacheOnly), request.retryPolicy,
            ))
        }
        val client = FizzyClient { accessToken("t"); baseUrl = base; executor = wrapper }
        // The client classifies the 504 from the request it built (no-cache):
        // a gateway error, sent once, since an app executor is never resent.
        val e = assertFailsWith<FizzyException> {
            client.forAccount("12345").boards.list(requestOptions = networkOnly)
        }
        assertFalse(e is FizzyException.CacheMiss)
        assertEquals(504, e.httpStatus)
        assertEquals(listOf("only-if-cached"), sent.map { it.headers[HttpHeaders.CacheControl] })
        stack.close()
    }

    @Test
    fun a504WithoutOnlyIfCachedIsRetriedUnderThatPolicy() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val policy = RetryPolicy(3, setOf(504), 1, RetryPolicy.Backoff.Constant)
        stack(sent = sent) { respond("", HttpStatusCode.GatewayTimeout, json) }.use { it.execute(request(policy = policy)) }
        assertEquals(3, sent.size)
    }

    // -- The auth strategy's credentials win, the request's other headers win; a bad content type is usage --

    @Test
    fun theAuthStrategysHeaderWinsOverTheRequests() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        stack(sent = sent) { respond("[]", HttpStatusCode.OK, json) }.use {
            it.execute(request(headers = Headers.build { append(HttpHeaders.Authorization, "Bearer stale"); append("X-Other", "kept") }))
        }
        assertEquals(listOf("Bearer t"), sent.single().headers.getAll(HttpHeaders.Authorization))
        assertEquals("kept", sent.single().headers["X-Other"])
    }

    @Test
    fun aCookieStrategysCookieWinsOverTheRequests() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        stack(sent = sent, block = { auth(CookieAuth("real")) }) { respond("[]", HttpStatusCode.OK, json) }.use {
            it.execute(request(headers = headersOf(HttpHeaders.Cookie, "session_token=stale")))
        }
        assertEquals(listOf("session_token=real"), sent.single().headers.getAll(HttpHeaders.Cookie))
    }

    @Test
    fun aRequestCookieRidesWhenTheStrategySetsNone() = runTest {
        // A bearer strategy sets no Cookie, so a request's own Cookie rides
        // beside its Authorization. (A MagicLinkFlow's request skips auth
        // altogether: see MagicLinkFlowAmbientAuthTest.)
        val sent = mutableListOf<HttpRequestData>()
        stack(sent = sent) { respond("[]", HttpStatusCode.OK, json) }.use {
            it.execute(request(headers = headersOf(HttpHeaders.Cookie, "pending_authentication_token=p")))
        }
        assertEquals("pending_authentication_token=p", sent.single().headers[HttpHeaders.Cookie])
        assertEquals("Bearer t", sent.single().headers[HttpHeaders.Authorization])
    }

    @Test
    fun aRequestHeaderReplacesTheStrategysNonOwnedHeaderOnEveryAttemptAndHop() = runTest {
        // A custom strategy setting a header no SDK owns: the request's value
        // (the caller's, or a wrapper's replacement) is the one sent, alone, on
        // the retry and on the same-origin redirect hop, as the SDK's own path
        // applies caller headers after auth.
        val sent = mutableListOf<HttpRequestData>()
        val policy = RetryPolicy(3, setOf(503), 1, RetryPolicy.Backoff.Constant)
        stack(sent = sent, block = { auth { r: HttpRequestBuilder -> r.header("X-Tenant", "from-auth"); r.header(HttpHeaders.Authorization, "Bearer a") } }) { n ->
            when (n) {
                1 -> respond("", HttpStatusCode.ServiceUnavailable, json)
                2 -> respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "$base/12345/boards/all.json"))
                else -> respond("[]", HttpStatusCode.OK, json)
            }
        }.use {
            it.execute(request(headers = headersOf("X-Tenant", "from-caller"), policy = policy))
        }
        assertEquals(3, sent.size)
        assertEquals(listOf("/12345/boards.json", "/12345/boards.json", "/12345/boards/all.json"), sent.map { it.url.encodedPath })
        sent.forEachIndexed { i, req ->
            assertEquals(listOf("from-caller"), req.headers.getAll("X-Tenant"), "send ${i + 1}")
            assertEquals(listOf("Bearer a"), req.headers.getAll(HttpHeaders.Authorization), "send ${i + 1}")
        }
    }

    @Test
    fun theRequestsAcceptAndUserAgentWinOverTheStrategysOnEveryAttemptAndHop() = runTest {
        // A shared strategy that also sets the descriptive headers: the request's
        // own Accept and User-Agent are sent, one of each, on the 503 retry and on
        // the same-origin redirect hop, beside the strategy's credential.
        val sent = mutableListOf<HttpRequestData>()
        val policy = RetryPolicy(3, setOf(503), 1, RetryPolicy.Backoff.Constant)
        val strategy = AuthStrategy { r ->
            r.header(HttpHeaders.Accept, "text/html")
            r.header(HttpHeaders.UserAgent, "shared-strategy/1")
            r.header(HttpHeaders.Authorization, "Bearer a")
        }
        stack(sent = sent, block = { auth(strategy) }) { n ->
            when (n) {
                1 -> respond("", HttpStatusCode.ServiceUnavailable, json)
                2 -> respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "$base/12345/boards/all.json"))
                else -> respond("[]", HttpStatusCode.OK, json)
            }
        }.use {
            it.execute(request(
                headers = Headers.build {
                    append(HttpHeaders.Accept, "application/json")
                    append(HttpHeaders.UserAgent, "fizzy-app/2")
                    // A transport header stays the transport's, never replayed.
                    append(HttpHeaders.Expect, "100-continue")
                },
                policy = policy,
            ))
        }
        assertEquals(listOf("/12345/boards.json", "/12345/boards.json", "/12345/boards/all.json"), sent.map { it.url.encodedPath })
        sent.forEachIndexed { i, req ->
            assertEquals(listOf("application/json"), req.headers.getAll(HttpHeaders.Accept), "send ${i + 1}")
            assertEquals(listOf("fizzy-app/2"), req.headers.getAll(HttpHeaders.UserAgent), "send ${i + 1}")
            assertEquals(listOf("Bearer a"), req.headers.getAll(HttpHeaders.Authorization), "send ${i + 1}")
            assertNull(req.headers[HttpHeaders.Expect], "send ${i + 1}")
        }
    }

    @Test
    fun aBodysContentTypeWinsOverTheStrategysOnEveryAttempt() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val policy = RetryPolicy(2, setOf(503), 1, RetryPolicy.Backoff.Constant)
        val strategy = AuthStrategy { r ->
            r.header(HttpHeaders.ContentType, "text/plain")
            r.header(HttpHeaders.Authorization, "Bearer a")
        }
        stack(sent = sent, block = { auth(strategy) }) { n ->
            if (n == 1) respond("", HttpStatusCode.ServiceUnavailable, json) else respond("{}", HttpStatusCode.OK, json)
        }.use {
            it.execute(request(
                method = HttpMethod.Post,
                headers = headersOf(HttpHeaders.ContentType, "application/json"),
                body = RequestBody.bytes("{}".encodeToByteArray(), "application/json"),
                policy = policy,
            ))
        }
        assertEquals(2, sent.size)
        sent.forEachIndexed { i, req ->
            assertEquals("application/json", req.body.contentType?.toString(), "send ${i + 1}")
            assertNull(req.headers[HttpHeaders.ContentType], "send ${i + 1}: no second Content-Type beside the body's")
            assertEquals(listOf("Bearer a"), req.headers.getAll(HttpHeaders.Authorization), "send ${i + 1}")
        }
    }

    @Test
    fun aBodyContentTypeThatDoesNotParseIsUsageAndNeverSent() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val e = assertFailsWith<FizzyException.Usage> {
            stack(sent = sent) { respond("{}", HttpStatusCode.OK, json) }.use {
                it.execute(request(method = HttpMethod.Post, body = RequestBody.bytes("x".encodeToByteArray(), "not a mime")))
            }
        }
        assertTrue("content type" in e.message!!, e.message)
        assertEquals(0, sent.size)
    }

    @Test
    fun aBodyIsSentWithItsOwnContentType() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        stack(sent = sent) { respond("{}", HttpStatusCode.OK, json) }.use {
            it.execute(request(method = HttpMethod.Post, body = RequestBody.bytes("{}".encodeToByteArray(), "application/json")))
        }
        assertEquals("application/json", sent.single().body.contentType?.toString())
    }

    // -- The origin it may reach, and the final URL --

    @Test
    fun aRequestOffTheConfiguredOriginIsUsageAndNeverSent() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        assertFailsWith<FizzyException.Usage> {
            stack(sent = sent) { respond("[]", HttpStatusCode.OK, json) }.use {
                it.execute(request(url = "https://elsewhere.test/12345/boards.json"))
            }
        }
        assertEquals(0, sent.size)
    }

    @Test
    fun aResponseAtTheRequestedUrlCarriesNoFinalUrl() = runTest {
        val response = stack { respond("[]", HttpStatusCode.OK, json) }.use { it.execute(request()) }
        assertNull(response.url)
        assertEquals("[]", response.body.decodeToString())
    }

    @Test
    fun aFollowedSameOriginRedirectCarriesTheFinalUrl() = runTest {
        val response = stack { n ->
            if (n == 1) respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "$base/12345/boards/all.json"))
            else respond("[]", HttpStatusCode.OK, json)
        }.use { it.execute(request()) }
        assertEquals("$base/12345/boards/all.json", response.url)
    }

    @Test
    fun aRelativeLocationResolvesAgainstTheUrlConfigureSent() = runTest {
        // configure moves only the first hop into another directory on the origin;
        // the relative Location answered there resolves against that sent URL.
        val sent = mutableListOf<HttpRequestData>()
        var runs = 0
        val options = RequestOptions(configure = { if (++runs == 1) url.encodedPath = "/12345/moved/boards.json" })
        val response = stack(sent = sent) { n ->
            if (n == 1) respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "next.json"))
            else respond("[]", HttpStatusCode.OK, json)
        }.use {
            it.execute(ExecutorRequest(
                OperationInfo(service = "Boards", operation = "ListBoards", resourceType = "board", isMutation = false),
                HttpMethod.Get, "$base/12345/boards.json", Headers.Empty, null, true, options, RetryPolicy.OPERATION_DEFAULT,
            ))
        }
        assertEquals(listOf("/12345/moved/boards.json", "/12345/moved/next.json"), sent.map { it.url.encodedPath })
        assertEquals("$base/12345/moved/next.json", response.url)
    }

    // -- Cancellation ends the attempt it interrupts --

    private class Paired : FizzyHooks {
        val events = mutableListOf<String>()
        val endErrors = mutableListOf<Throwable?>()
        override fun onRequestStart(info: RequestInfo) { events += "start ${info.attempt}" }
        override fun onRequestEnd(info: RequestInfo, result: RequestResult) {
            events += "end ${info.attempt}"
            endErrors += result.error
        }
        override fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) { events += "retry" }
    }

    @Test
    fun cancellingASuspendedTransportEndsTheAttemptOnceAndStartsNoOther() = runTest {
        // The first attempt answers 503 and is retried; the second suspends in
        // the transport until the caller cancels. Each start has one end, the
        // cancelled one carrying the cancellation, and nothing starts after it.
        val hooks = Paired()
        val entered = CompletableDeferred<Unit>()
        var sends = 0
        val inner = DefaultExecutor {
            accessToken("t")
            baseUrl = base
            this.hooks = hooks
            engine = MockEngine {
                if (++sends == 1) {
                    respond("", HttpStatusCode.ServiceUnavailable, json)
                } else {
                    entered.complete(Unit)
                    awaitCancellation()
                }
            }
        }
        val job = launch { inner.execute(request(policy = RetryPolicy(3, setOf(503), 1, RetryPolicy.Backoff.Constant))) }
        entered.await()
        job.cancelAndJoin()
        inner.close()
        assertEquals(listOf("start 1", "end 1", "retry", "start 2", "end 2"), hooks.events)
        assertIs<CancellationException>(hooks.endErrors.last())
        assertEquals(2, sends)
    }

    // -- An Error from auth, configure or the transport ends the attempt --

    @Test
    fun anErrorFromADelegatedDefaultExecutorsAuthEndsBothRequestHooksAndReachesTheCallerAsItself() = runTest {
        val thrown = NotImplementedError("authenticate is not implemented")
        val innerHooks = Paired()
        val outerHooks = Paired()
        var sends = 0
        val inner = DefaultExecutor {
            auth { _: HttpRequestBuilder -> throw thrown }
            baseUrl = base
            hooks = innerHooks
            engine = MockEngine { sends++; respond("[]", HttpStatusCode.OK, json) }
        }
        val client = FizzyClient {
            baseUrl = base
            hooks = outerHooks
            executor = RequestExecutor { inner.execute(it) }
        }
        val caught = assertFailsWith<NotImplementedError> { client.forAccount("12345").boards.list() }
        client.close()
        inner.close()
        assertSame(thrown, caught)
        assertEquals(0, sends)
        assertEquals(listOf("start 1", "end 1"), innerHooks.events, "the default executor's own attempt")
        assertSame(thrown, innerHooks.endErrors.single())
        assertEquals(listOf("start 1", "end 1"), outerHooks.events, "the app executor's request")
        assertSame(thrown, outerHooks.endErrors.single())
    }

    @Test
    fun anErrorFromConfigureOrTheTransportEndsTheAttemptAndReachesTheCallerAsItself() = runTest {
        val cases = listOf("configure", "transport")
        for (case in cases) {
            val thrown = NotImplementedError("$case is not implemented")
            val hooks = Paired()
            val inner = DefaultExecutor {
                accessToken("t")
                baseUrl = base
                this.hooks = hooks
                engine = MockEngine { if (case == "transport") throw thrown else respond("[]", HttpStatusCode.OK, json) }
            }
            val options = if (case == "configure") RequestOptions(configure = { throw thrown }) else RequestOptions.Default
            val r = request()
            val caught = assertFailsWith<NotImplementedError>(case) {
                inner.execute(ExecutorRequest(r.operation, r.method, r.url, r.headers, null, true, options, r.retryPolicy))
            }
            inner.close()
            assertEquals(listOf("start 1", "end 1"), hooks.events, case)
            assertSame(caught, hooks.endErrors.single(), "$case: the hook and the caller see one instance")
            if (case == "transport") {
                // Leaving the engine's coroutine, kotlinx.coroutines' stack-trace
                // recovery (on under -ea) may copy it, keeping the original as cause.
                assertTrue(caught === thrown || caught.cause === thrown, case)
            } else {
                assertSame(thrown, caught, case)
            }
        }
    }

    @Test
    fun anErrorFromAnUploadsAuthEndsItsAttemptAndReachesTheCallerAsItself() = runTest {
        val thrown = NotImplementedError("authenticate is not implemented")
        val hooks = Paired()
        var sends = 0
        val client = FizzyClient {
            auth { _: HttpRequestBuilder -> throw thrown }
            baseUrl = base
            this.hooks = hooks
            engine = MockEngine { sends++; respond("{}", HttpStatusCode.OK, json) }
        }
        val caught = assertFailsWith<NotImplementedError> {
            client.httpClient.requestBinaryWithRetry(HttpMethod.Post, "$base/12345/uploads", byteArrayOf(1), "application/octet-stream")
        }
        client.close()
        assertSame(thrown, caught)
        assertEquals(0, sends)
        assertEquals(listOf("start 1", "end 1"), hooks.events)
        assertSame(thrown, hooks.endErrors.single())
    }

    @Test
    fun cancellingASuspendedUploadEndsItsAttempt() = runTest {
        val hooks = Paired()
        val entered = CompletableDeferred<Unit>()
        val client = FizzyClient {
            accessToken("t")
            baseUrl = base
            this.hooks = hooks
            engine = MockEngine {
                entered.complete(Unit)
                awaitCancellation()
            }
        }
        val job = launch {
            client.httpClient.requestBinaryWithRetry(HttpMethod.Post, "$base/12345/uploads", byteArrayOf(1), "application/octet-stream")
        }
        entered.await()
        job.cancelAndJoin()
        client.close()
        assertEquals(listOf("start 1", "end 1"), hooks.events)
        assertIs<CancellationException>(hooks.endErrors.single())
    }

    @Test
    fun aLinearOrConstantDelayIsTheCurvePlusJitter() {
        assertTrue(FizzyHttpClient.calculateBackoffDelay(2_000L, 5, RetryPolicy.Backoff.Constant) in 2_000L..2_100L)
        assertTrue(FizzyHttpClient.calculateBackoffDelay(2_000L, 3, RetryPolicy.Backoff.Linear) in 6_000L..6_100L)
        assertTrue(FizzyHttpClient.calculateBackoffDelay(2_000L, 3) in 8_000L..8_100L)
    }

    @Test
    fun aStreamingBodyIsSentAsItsSourceGivesIt() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        var opened = 0
        val bytes = "streamed".encodeToByteArray()
        val body = RequestBody.stream("application/octet-stream", bytes.size.toLong()) { opened++; ByteReadChannel(bytes) }
        var received: ByteArray? = null
        DefaultExecutor {
            accessToken("t")
            baseUrl = base
            engine = MockEngine { req ->
                sent += req
                // MockEngine writes a streaming body only when it is read.
                received = req.body.toByteArray()
                respond("{}", HttpStatusCode.OK, json)
            }
        }.use { it.execute(request(method = HttpMethod.Post, body = body)) }
        assertEquals(1, opened)
        assertEquals("streamed", received?.decodeToString())
        assertEquals("application/octet-stream", sent.single().body.contentType?.toString())
        assertEquals(bytes.size.toLong(), sent.single().body.contentLength)
    }

    // -- The protections of fizzy-sdk #266, #268 and #269, on the executor path --

    private val strategies: List<Pair<String, FizzyClientBuilder.() -> Unit>> = listOf(
        "bearer" to { accessToken("bearer-secret") },
        "cookie" to { auth(CookieAuth("session-secret")) },
        "custom" to { auth { r: HttpRequestBuilder -> r.header("X-Api-Key", "custom-secret") } },
    )

    private fun redirecting(sent: MutableList<HttpRequestData>, location: String): MockRequestHandleScope.(Int) -> HttpResponseData = {
        val last = sent.last()
        if (last.url.host == "fizzy.do" && last.url.encodedPath.removeSuffix(".json") == "/999/boards/abc123") {
            respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, location))
        } else {
            respond("""{"id":"abc123","name":"B","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://x/1"}""", HttpStatusCode.OK, json)
        }
    }

    private fun assertRefusedOffOrigin(outcome: Result<*>, sent: List<HttpRequestData>, label: String, origin: String) {
        val foreign = sent.filter { it.url.host != "fizzy.do" || it.url.protocol.name != "https" }
        assertTrue(foreign.isEmpty(), "$label: sent off the origin: " + foreign.joinToString { it.url.toString() })
        val e = assertFailsWith<FizzyException.Usage>(label) { outcome.getOrThrow() }
        assertEquals(1, sent.size, "$label: a refused redirect is not retried")
        assertFalse(e.retryable, label)
        assertTrue(origin in e.message!!, "$label: ${e.message}")
        assertFalse("/collect" in e.message!!, "$label: ${e.message}")
    }

    @Test
    fun aRedirectOffTheOriginIsRefusedByTheDefaultExecutorWithNothingSentThere() = runTest {
        for ((location, origin) in listOf("https://storage.test/collect?sig=1" to "https://storage.test", "http://fizzy.do/collect?sig=1" to "http://fizzy.do")) {
            for ((name, configure) in strategies) {
                val sent = mutableListOf<HttpRequestData>()
                val outcome = stack(sent = sent, block = configure, answer = redirecting(sent, location)).use {
                    runCatching { it.execute(request(path = "/999/boards/abc123.json")) }
                }
                assertRefusedOffOrigin(outcome, sent, "$name -> $location", origin)
            }
        }
    }

    @Test
    fun aRedirectOffTheOriginIsRefusedThroughAClientOverTheDefaultExecutor() = runTest {
        for ((name, configure) in strategies) {
            val sent = mutableListOf<HttpRequestData>()
            val inner = stack(sent = sent, block = configure, answer = redirecting(sent, "https://storage.test/collect?sig=1"))
            val client = FizzyClient { baseUrl = base; executor = inner }
            val outcome = runCatching { client.forAccount("999").boards.get("abc123") }
            assertRefusedOffOrigin(outcome, sent, "client $name", "https://storage.test")
            client.close()
            inner.close()
        }
    }

    private val secret = "SECRETVALUE"

    private fun assertNoSecret(e: Throwable?, context: String) {
        var cur = e
        var depth = 0
        while (cur != null && depth < 8) {
            for (text in listOf(cur.message ?: "", cur.toString(), cur.stackTraceToString(), (cur as? FizzyException)?.hint ?: "")) {
                assertFalse(secret in text, "$context: the secret leaked at depth $depth: $text")
            }
            cur = cur.cause
            depth++
        }
    }

    private class EndSpy : FizzyHooks {
        val errors = mutableListOf<Throwable?>()
        override fun onRequestEnd(info: RequestInfo, result: RequestResult) { errors += result.error }
    }

    @Test
    fun aCredentialKtorRefusesIsRefusedByTheDefaultExecutorWithoutItsValue() = runTest {
        val credentials: List<Pair<String, FizzyClientBuilder.() -> Unit>> = listOf(
            "bearer LF" to { accessToken("x\n$secret") },
            "bearer NUL" to { accessToken("x\u0000$secret") },
            "cookie" to { auth(CookieAuth("x\r\n$secret")) },
        )
        for ((name, configure) in credentials) {
            var sent = 0
            val spy = EndSpy()
            val inner = DefaultExecutor {
                configure()
                baseUrl = base
                hooks = spy
                engine = MockEngine { sent++; respond("[]", HttpStatusCode.OK, json) }
            }
            val e = assertFailsWith<FizzyException.Auth>(name) { inner.execute(request()) }
            assertNull(e.cause, "$name: the refusal keeps no cause")
            assertNull(e.httpStatus, name)
            assertNoSecret(e, "$name: thrown error")
            spy.errors.forEach { assertNoSecret(it, "$name: RequestResult.error") }

            // And through a client whose executor is that DefaultExecutor.
            val client = FizzyClient { baseUrl = base; executor = inner }
            val viaClient = assertFailsWith<FizzyException.Auth>(name) { client.forAccount("12345").boards.list() }
            assertNoSecret(viaClient, "$name: client error")
            assertEquals(0, sent, "$name: nothing was sent")
            client.close()
            inner.close()
        }
    }

    @Test
    fun aTransportTimeoutOnASignedUrlRendersNoQueryThroughTheDefaultExecutor() = runTest {
        val spy = EndSpy()
        val inner = DefaultExecutor {
            accessToken("t")
            baseUrl = "http://localhost:3000"
            enableRetry = false
            hooks = spy
            engine = MockEngine { r -> throw HttpRequestTimeoutException(r) }
        }
        val e = assertFailsWith<FizzyException.Network> {
            inner.execute(request(url = "http://localhost:3000/blob?signature=$secret"))
        }
        assertIs<HttpRequestTimeoutException>(e.cause)
        assertTrue("http://localhost:3000/blob" in e.message!!, e.message)
        assertNoSecret(e, "thrown error")
        assertEquals(1, spy.errors.size)
        assertNoSecret(spy.errors.single(), "RequestResult.error")
        inner.close()
    }
}
