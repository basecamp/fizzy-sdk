package com.basecamp.fizzy.testing

import com.basecamp.fizzy.CachePolicy
import com.basecamp.fizzy.DefaultExecutor
import com.basecamp.fizzy.ExecutorRequest
import com.basecamp.fizzy.ExecutorResponse
import com.basecamp.fizzy.FizzyException
import com.basecamp.fizzy.RequestBody
import com.basecamp.fizzy.RequestExecutor
import com.basecamp.fizzy.RetryPolicy
import io.ktor.client.HttpClient
import io.ktor.client.engine.cio.CIO
import io.ktor.client.request.header
import io.ktor.client.request.request
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsBytes
import io.ktor.http.ContentType
import io.ktor.http.Headers
import io.ktor.http.HttpMethod
import io.ktor.http.content.ByteArrayContent
import io.ktor.utils.io.toByteArray
import com.basecamp.fizzy.ExecutorException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.Collections
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class ExecutorConformanceTest {

    private val defaults = mutableListOf<DefaultExecutor>()

    private fun default(baseUrl: String): DefaultExecutor = DefaultExecutor {
        accessToken("conformance-token")
        this.baseUrl = baseUrl
    }.also { defaults.add(it) }

    private fun run(
        caseTimeout: Duration? = null,
        executorFor: (String) -> RequestExecutor,
    ): ExecutorConformance.Report =
        try {
            // No budget given: the public entry point's own default.
            if (caseTimeout == null) ExecutorConformance.check(executorFor) else ExecutorConformance.check(caseTimeout, executorFor)
        } finally {
            defaults.forEach { it.close() }
            defaults.clear()
            closeRaws()
        }

    private fun failed(report: ExecutorConformance.Report): Set<String> = report.failures.map { it.name }.toSet()

    private fun detail(report: ExecutorConformance.Report, case: String): String =
        report.results.single { it.name == case }.detail

    private fun cacheOnly(request: ExecutorRequest): Boolean =
        request.headers.getAll("Cache-Control").orEmpty().flatMap { it.split(',') }
            .any { it.trim().equals("only-if-cached", ignoreCase = true) }

    /**
     * Sends a cache-only request as a plain read, throws the 200 away and
     * reports the miss: the outcome the case already accepted, at the cost of
     * a full read from the origin. [breaks] picks the requests it does it to.
     */
    private fun readsPlainThenMisses(baseUrl: String, breaks: (ExecutorRequest) -> Boolean): RequestExecutor {
        val inner = default(baseUrl)
        return RequestExecutor { request ->
            if (cacheOnly(request) && breaks(request)) {
                val plain = Headers.build {
                    request.headers.forEach { name, values -> if (!name.equals("Cache-Control", true)) appendAll(name, values) }
                }
                inner.execute(
                    ExecutorRequest(
                        request.operation, request.method, request.url, plain,
                        request.body, request.idempotent, request.requestOptions, request.retryPolicy,
                    ),
                )
                throw ExecutorException.CacheMiss()
            } else {
                inner.execute(request)
            }
        }
    }

    @Test
    fun anExecutorThatSendsTheCacheOnlyRequestWithoutTheDirectiveIsCaught() {
        val report = run { baseUrl -> readsPlainThenMisses(baseUrl) { "/cached" in it.url } }
        assertEquals(setOf("cache-miss"), failed(report), report.toString())
        assertTrue(detail(report, "cache-miss").contains("/cached reached the server without only-if-cached"), report.toString())
    }

    @Test
    fun anExecutorThatSendsAClientsCacheOnlyReadWithoutTheDirectiveIsCaught() {
        val report = run { baseUrl -> readsPlainThenMisses(baseUrl) { "/cached" !in it.url } }
        assertEquals(setOf("cache-miss"), failed(report), report.toString())
        assertTrue(detail(report, "cache-miss").contains("/1/boards"), report.toString())
        assertTrue(detail(report, "cache-miss").contains("reached the server without only-if-cached"), report.toString())
    }

    @Test
    fun anExecutorThatUploadsAStreamTwiceIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                // A stream is a factory, so the second send reopens it whole.
                if (request.body?.source is RequestBody.Source.Stream) {
                    inner.execute(request).also { inner.execute(request) }
                } else {
                    inner.execute(request)
                }
            }
        }
        assertEquals(setOf("streaming-body"), failed(report), report.toString())
        assertTrue(detail(report, "streaming-body").contains("the upload reached the server 2 times, not once"), report.toString())
    }

    @Test
    fun anExecutorThatLeavesACancelledSendRunningIsCaught() {
        // Sends in a scope of its own, so the caller's cancellation ends the
        // await (the case sees a prompt CancellationException) but not the send.
        val detached = CoroutineScope(Dispatchers.IO + SupervisorJob())
        val sends = Collections.synchronizedList(mutableListOf<Deferred<ExecutorResponse>>())
        val report = try {
            ExecutorConformance.check { baseUrl ->
                val inner = default(baseUrl)
                RequestExecutor { request -> detached.async { inner.execute(request) }.also { sends.add(it) }.await() }
            }
        } finally {
            // The suite released the stall, so the detached send finishes;
            // its outcome stays in its Deferred, then the executor closes.
            runBlocking { withTimeoutOrNull(5_000) { sends.toList().forEach { runCatching { it.join() } } } }
            detached.cancel()
            defaults.forEach { it.close() }
            defaults.clear()
        }
        assertEquals(setOf("cancellation"), failed(report), report.toString())
        assertTrue(detail(report, "cancellation").contains("cancelling the call left the request open at the server"), report.toString())
    }

    @Test
    fun anExecutorThatCancelsOnlyOneOfTwoSendsIsCaught() {
        // Hedges the held GET: a second send in a scope of its own, beside the
        // first in the caller's. Cancelled, it ends the first send (whose
        // connection closes) and leaves the second running detached.
        val detached = CoroutineScope(Dispatchers.IO + SupervisorJob())
        val sends = Collections.synchronizedList(mutableListOf<Deferred<ExecutorResponse>>())
        val report = try {
            ExecutorConformance.check { baseUrl ->
                val inner = default(baseUrl)
                RequestExecutor { request ->
                    if (request.url.endsWith("/stall")) {
                        sends.add(detached.async { inner.execute(request) })
                        try {
                            inner.execute(request)
                        } catch (e: kotlinx.coroutines.CancellationException) {
                            // Lets the second send reach the server before
                            // execute ends, so the case's verdict sees it.
                            withContext(NonCancellable) { delay(500) }
                            throw e
                        }
                    } else {
                        inner.execute(request)
                    }
                }
            }
        } finally {
            // The suite released the stall, so the detached send finishes.
            runBlocking { withTimeoutOrNull(5_000) { sends.toList().forEach { runCatching { it.join() } } } }
            detached.cancel()
            defaults.forEach { it.close() }
            defaults.clear()
        }
        assertEquals(setOf("cancellation"), failed(report), report.toString())
        assertTrue(detail(report, "cancellation").contains("cancelling the call left the request open at the server"), report.toString())
        assertTrue(detail(report, "cancellation").contains("1 of 2 held exchanges closed"), report.toString())
    }


    // write-redirect-not-followed, error-keeps-stored, redirected-read-whole

    private val raws = mutableListOf<HttpClient>()

    /**
     * A Ktor client that follows no redirect and validates no status: what an
     * app executor sends on when it is to see every 3xx itself.
     */
    private fun rawClient(): HttpClient = HttpClient(CIO) {
        followRedirects = false
        expectSuccess = false
    }.also { synchronized(raws) { raws.add(it) } }

    private fun closeRaws() = synchronized(raws) {
        raws.forEach { it.close() }
        raws.clear()
    }

    private suspend fun send(
        client: HttpClient,
        request: ExecutorRequest,
        url: String = request.url,
    ): ExecutorResponse {
        val body = request.body
        val bytes = body?.open()?.toByteArray()
        val response = client.request(url) {
            method = request.method
            request.headers.forEach { name, values ->
                if (!name.equals("Content-Type", true) && !name.equals("Content-Length", true)) {
                    values.forEach { header(name, it) }
                }
            }
            if (body != null && bytes != null) setBody(ByteArrayContent(bytes, ContentType.parse(body.contentType)))
        }
        return ExecutorResponse(response.status.value, response.headers, response.bodyAsBytes())
    }

    /**
     * Follows every redirect it is answered with, writes included, with the
     * same method, headers and body: what an OkHttp client with
     * followRedirects on, or a Ktor HttpRedirect with checkHttpMethod off,
     * does to a PATCH.
     */
    private fun followsRedirects(): RequestExecutor {
        val client = rawClient()
        return RequestExecutor { request ->
            var url = request.url
            var response = send(client, request)
            var hops = 0
            while (response.status in 300..399 && hops < 5) {
                val location = response.headers["Location"] ?: break
                url = java.net.URI(url).resolve(location).toString()
                hops++
                response = send(client, request, url)
            }
            response
        }
    }

    /**
     * An app executor with a store of its own, over a client that follows no
     * redirect. A GET under cacheOnly is answered from the store or misses;
     * under networkOnly it goes to the origin; under default the store answers
     * when it holds the URL. What it stores is its [mode]'s.
     */
    private inner class StoringExecutor(private val mode: Mode) : RequestExecutor {
        private val client = rawClient()
        private val store = java.util.concurrent.ConcurrentHashMap<String, ExecutorResponse>()
        private val answered = Collections.synchronizedList(mutableListOf<String>())

        /** How many times the store answered a GET of [path]. */
        fun storeAnswers(path: String): Int = synchronized(answered) { answered.count { it == path } }

        override suspend fun execute(request: ExecutorRequest): ExecutorResponse {
            val get = request.method == HttpMethod.Get
            val policy = request.requestOptions[CachePolicy.Key]
            // Fizzy's suite asks for a cache-only read by the CachePolicy
            // option or by the only-if-cached directive alone; both are one.
            val cacheOnlyRead = get && (policy == CachePolicy.CacheOnly || cacheOnly(request))
            val hit = if (get && policy != CachePolicy.NetworkOnly) store[request.url] else null
            if (hit != null) {
                answered.add(java.net.URI(request.url).path)
                return hit
            }
            if (cacheOnlyRead) throw ExecutorException.CacheMiss()
            val response = send(client, request)
            if (!get) return response
            // A 304 is no representation of the resource; this store keeps none.
            val kept = response.status in 200..399 && response.status != 304
            when (mode) {
                Mode.KeepsWhatTheOriginSent -> if (kept) store[request.url] = response
                Mode.StoresEveryStatus -> store[request.url] = response
                Mode.DropsOnError -> if (kept) store[request.url] = response else store.remove(request.url)
                Mode.KeepsRedirectsAs200 -> when (response.status) {
                    in 200..299 -> store[request.url] = response
                    in 300..399 -> store[request.url] = ExecutorResponse(200, response.headers, response.body)
                }
            }
            return response
        }
    }

    private enum class Mode {
        /** Keeps a 2xx or 3xx as the origin sent it; a 5xx leaves the entry. */
        KeepsWhatTheOriginSent,

        /** Wrong: keeps whatever came back, a 5xx included. */
        StoresEveryStatus,

        /** Wrong: removes the entry on any status but a 2xx or 3xx. */
        DropsOnError,

        /** Wrong: keeps a 3xx as a 200 with the 3xx's (empty) body. */
        KeepsRedirectsAs200,
    }

    private fun passed(report: ExecutorConformance.Report, case: String): Boolean =
        report.results.single { it.name == case }.passed

    @Test
    fun anExecutorThatFollowsAWritesRedirectIsCaught() {
        val report = run { followsRedirects() }
        assertFalse(passed(report, "write-redirect-not-followed"), report.toString())
        val failures = detail(report, "write-redirect-not-followed").split("; ")
        assertTrue(failures.any { it.startsWith("PUT answered 302") && "was followed" in it }, report.toString())
        assertTrue(failures.any { it.startsWith("POST answered 307") && "was followed" in it }, report.toString())
        assertTrue(failures.any { it.startsWith("client:") && "was followed" in it }, report.toString())
        assertTrue(failures.contains("client: a board update answered 302 succeeded"), report.toString())
    }

    @Test
    fun anExecutorThatTurnsAWritesRedirectIntoAGetIsCaught() {
        // What most stacks do to a 301, 302 or 303 answering a write: a
        // bodiless GET of the Location, whose 200 reads as the write's success.
        val client = rawClient()
        val report = run {
            RequestExecutor { request ->
                val response = send(client, request)
                val location = response.headers["Location"]
                if (request.method != HttpMethod.Get && response.status in 300..399 && location != null) {
                    val get = ExecutorRequest(
                        request.operation, HttpMethod.Get, java.net.URI(request.url).resolve(location).toString(),
                        Headers.build { request.headers.forEach { n, v -> if (!n.equals("Content-Type", true)) appendAll(n, v) } },
                        null, true, request.requestOptions, request.retryPolicy,
                    )
                    send(client, get)
                } else {
                    response
                }
            }
        }
        val failures = detail(report, "write-redirect-not-followed").split("; ")
        assertTrue(failures.any { it.startsWith("PUT answered 302: executor returned 200") }, report.toString())
        assertTrue(failures.any { it.startsWith("POST answered 307: executor returned 200") }, report.toString())
        assertTrue(failures.contains("client: a board update answered 302 succeeded"), report.toString())
    }

    @Test
    fun anExecutorThatDropsTheRedirectsRequestIdIsCaught() {
        val client = rawClient()
        val report = run {
            RequestExecutor { request ->
                val response = send(client, request)
                ExecutorResponse(
                    response.status,
                    Headers.build { response.headers.forEach { n, v -> if (!n.equals("X-Request-Id", true)) appendAll(n, v) } },
                    response.body,
                )
            }
        }
        assertEquals(
            "PUT answered 302: the returned 302 carries X-Request-Id null, not req-302; " +
                "POST answered 307: the returned 307 carries X-Request-Id null, not req-307; " +
                "client: a board update answered 302 surfaced api_error 302 with request id null, not req-302",
            detail(report, "write-redirect-not-followed"),
            report.toString(),
        )
    }

    /**
     * Throws the SDK's api_error for a write's 3xx instead of returning it:
     * allowed, so long as the error carries the response's request id.
     */
    private fun throwsOnAWritesRedirect(keepRequestId: Boolean): RequestExecutor {
        val client = rawClient()
        return RequestExecutor { request ->
            val response = send(client, request)
            if (request.method != HttpMethod.Get && request.method != HttpMethod.Head && response.status in 300..399) {
                val id = if (keepRequestId) response.headers["X-Request-Id"] else null
                throw FizzyException.Api("HTTP ${response.status}", response.status, requestId = id)
            }
            response
        }
    }

    @Test
    fun anExecutorThatThrowsApiErrorCarryingTheRequestIdPasses() {
        val report = run { throwsOnAWritesRedirect(keepRequestId = true) }
        assertTrue(passed(report, "write-redirect-not-followed"), report.toString())
    }

    @Test
    fun anExecutorThatThrowsApiErrorWithoutTheRequestIdIsCaught() {
        val report = run { throwsOnAWritesRedirect(keepRequestId = false) }
        assertEquals(
            "PUT answered 302: executor threw api_error 302 with request id null, not req-302; " +
                "POST answered 307: executor threw api_error 307 with request id null, not req-307; " +
                "client: a board update answered 302 surfaced api_error 302 with request id null, not req-302",
            detail(report, "write-redirect-not-followed"),
            report.toString(),
        )
    }

    @Test
    fun aStoringExecutorPassesFromItsStore() {
        var executor: StoringExecutor? = null
        val report = run { StoringExecutor(Mode.KeepsWhatTheOriginSent).also { if (executor == null) executor = it } }
        assertTrue(passed(report, "write-redirect-not-followed"), report.toString())
        assertTrue(passed(report, "error-keeps-stored"), report.toString())
        assertTrue(passed(report, "redirected-read-whole"), report.toString())
        assertTrue(detail(report, "error-keeps-stored").startsWith("the stored copy answered"), report.toString())
        assertEquals("three reads came back as the redirect or the target (302, 302, 302)", detail(report, "redirected-read-whole"))
        val store = executor!!
        // The generated read sends /1/boards/11, without .json.
        assertEquals(3, store.storeAnswers("/1/boards/11"), "the cache-only reads came from the store")
        assertEquals(2, store.storeAnswers("/1/boards/12"), "reads 2 and 3 were the stored 302")
    }

    @Test
    fun anExecutorThatStoresA5xxIsCaught() {
        val report = run { StoringExecutor(Mode.StoresEveryStatus) }
        assertEquals(
            "503: the cache-only read after it surfaced api_error (HTTP 503): the 503 replaced the stored copy; " +
                "500: the cache-only read after it surfaced api_error (HTTP 500): the 500 replaced the stored copy",
            detail(report, "error-keeps-stored"),
            report.toString(),
        )
    }

    @Test
    fun anExecutorThatDropsItsEntryOnA5xxIsCaught() {
        val report = run { StoringExecutor(Mode.DropsOnError) }
        assertEquals(
            "503: the cache-only read after it missed: the 503 removed the stored copy, which a 5xx leaves alone; " +
                "500: the cache-only read after it missed: the 500 removed the stored copy, which a 5xx leaves alone",
            detail(report, "error-keeps-stored"),
            report.toString(),
        )
    }

    @Test
    fun anExecutorThatKeepsARedirectAsAnEmpty200IsCaught() {
        val report = run { StoringExecutor(Mode.KeepsRedirectsAs200) }
        assertEquals(
            "read 2: returned 200 with 0 bytes that are not the target's; " +
                "a redirect's empty body kept as a 200 is read as the answer; " +
                "read 3: returned 200 with 0 bytes that are not the target's; " +
                "a redirect's empty body kept as a 200 is read as the answer",
            detail(report, "redirected-read-whole"),
            report.toString(),
        )
    }

    @Test
    fun anExecutorThatAnswersTheReadWithAnother200BodyIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                if (request.url.endsWith("/1/boards/12")) {
                    ExecutorResponse(200, Headers.build { append("Content-Type", "application/json") }, "{}".encodeToByteArray())
                } else {
                    inner.execute(request)
                }
            }
        }
        assertEquals(setOf("redirected-read-whole"), failed(report), report.toString())
        assertTrue(detail(report, "redirected-read-whole").startsWith("read 1: returned 200 with 2 bytes that are not the target's"), report.toString())
    }

    /** Answers redirected-read-whole's read with [status] and [location] itself; everything else goes to the default stack. */
    private fun answersTheRead(baseUrl: String, status: Int, location: (String) -> String): RequestExecutor {
        val inner = default(baseUrl)
        return RequestExecutor { request ->
            if (request.url.endsWith("/1/boards/12")) {
                ExecutorResponse(status, Headers.build { append("Location", location(baseUrl)) })
            } else {
                inner.execute(request)
            }
        }
    }

    @Test
    fun anExecutorThatAnswersTheReadWithAnotherLocationIsCaught() {
        val report = run { baseUrl -> answersTheRead(baseUrl, 302) { "/elsewhere/redirected-read/target?sig=conformance" } }
        assertEquals(setOf("redirected-read-whole"), failed(report), report.toString())
        assertEquals(
            (1..3).joinToString("; ") {
                "read $it: returned 302 with Location /elsewhere/redirected-read/target?sig=conformance, not the redirect the server sent"
            },
            detail(report, "redirected-read-whole"),
            report.toString(),
        )
    }

    @Test
    fun anExecutorThatDropsTheRedirectsQueryIsCaught() {
        val report = run { baseUrl -> answersTheRead(baseUrl, 302) { "/redirected-read/target" } }
        assertEquals(setOf("redirected-read-whole"), failed(report), report.toString())
        assertEquals(
            (1..3).joinToString("; ") {
                "read $it: returned 302 with Location /redirected-read/target, not the redirect the server sent"
            },
            detail(report, "redirected-read-whole"),
            report.toString(),
        )
    }

    @Test
    fun anExecutorThatReturnsTheRedirectsLocationAsSentPasses() {
        // The control for the two above: the relative Location the server
        // sends, and its absolute form, both resolve to the target.
        for (location in listOf<(String) -> String>({ "/redirected-read/target?sig=conformance" }, { "$it/redirected-read/target?sig=conformance" })) {
            val report = run { baseUrl -> answersTheRead(baseUrl, 302, location) }
            assertTrue(report.passed, report.toString())
        }
    }

    @Test
    fun anExecutorThatAddsUserinfoToTheRedirectIsCaught() {
        val report = run { baseUrl ->
            answersTheRead(baseUrl, 302) { it.replace("http://", "http://user@") + "/redirected-read/target?sig=conformance" }
        }
        assertEquals(setOf("redirected-read-whole"), failed(report), report.toString())
        assertTrue(
            detail(report, "redirected-read-whole").startsWith("read 1: returned 302 with Location http://user@127.0.0.1:"),
            report.toString(),
        )
        assertTrue(detail(report, "redirected-read-whole").contains("not the redirect the server sent"), report.toString())
    }

    @Test
    fun anExecutorThatAnswersTheReadWithAnotherRedirectStatusIsCaught() {
        val report = run { baseUrl -> answersTheRead(baseUrl, 307) { "$it/redirected-read/target?sig=conformance" } }
        assertEquals(setOf("redirected-read-whole"), failed(report), report.toString())
        assertTrue(
            detail(report, "redirected-read-whole").startsWith("read 1: returned 307 with Location http://127.0.0.1:"),
            report.toString(),
        )
        assertTrue(detail(report, "redirected-read-whole").contains("not the redirect the server sent"), report.toString())
    }

    /**
     * Resends an idempotent, bodiless request answered 500 to 599 up to
     * [waits].size more times, waiting each of [waits] first: an app
     * executor's own read retry (SPEC §13 rule 2), as Ktor's HttpRequestRetry
     * does, with real waits. It counts each status [inner] answered, per path.
     */
    private class SlowRetrying(
        private val inner: RequestExecutor,
        private val waits: List<Duration> = listOf(100.milliseconds, 200.milliseconds, 400.milliseconds),
    ) : RequestExecutor {
        private val answered = Collections.synchronizedList(mutableListOf<Pair<String, Int>>())

        /** How many of [inner]'s answers to [path] were [status]. */
        fun answers(path: String, status: Int): Int = synchronized(answered) { answered.count { it == path to status } }

        override suspend fun execute(request: ExecutorRequest): ExecutorResponse {
            var response = send(request)
            for (wait in waits) {
                if (!request.idempotent || request.body != null || response.status !in 500..599) break
                delay(wait)
                response = send(request)
            }
            return response
        }

        private suspend fun send(request: ExecutorRequest): ExecutorResponse =
            inner.execute(request).also { answered.add(java.net.URI(request.url).path to it.status) }
    }

    @Test
    fun anExecutorThatRetriesAFailedReadWithRealWaitsPasses() {
        val bare = run { StoringExecutor(Mode.KeepsWhatTheOriginSent) }
        var retrying: SlowRetrying? = null
        // The default budget: each 5xx read here waits 0.7 s, where a real
        // policy waits about 10 s, both well inside it.
        val report = run { SlowRetrying(StoringExecutor(Mode.KeepsWhatTheOriginSent)).also { if (retrying == null) retrying = it } }
        assertEquals(failed(bare), failed(report), report.toString())
        assertTrue(passed(report, "error-keeps-stored"), report.toString())
        assertTrue(detail(report, "error-keeps-stored").startsWith("the stored copy answered"), report.toString())
        val executor = retrying!!
        // Each 5xx read was sent four times (once, then three retries), and
        // the case still read the stored copy after it.
        assertEquals(4, executor.answers("/1/boards/11", 503), report.toString())
        assertEquals(4, executor.answers("/1/boards/11", 500), report.toString())
    }

    @Test
    fun eachCaseHasSixtySecondsByDefault() {
        // Room for a read-retry policy like Ktor's defaults: about 10 s for
        // each of error-keeps-stored's two failing reads.
        assertEquals(60.seconds, ExecutorConformance.DEFAULT_CASE_TIMEOUT)
    }

    @Test
    fun aRetryingExecutorRunsOutOfASmallerBudget() {
        // 1.4 s of waits in error-keeps-stored against a 500 ms budget.
        val report = run(500.milliseconds) { SlowRetrying(StoringExecutor(Mode.KeepsWhatTheOriginSent)) }
        assertFalse(passed(report, "error-keeps-stored"), report.toString())
        assertEquals("did not finish within 500ms", detail(report, "error-keeps-stored"), report.toString())
    }

    @Test
    fun aCaseHeldUpPastItsBudgetInABlockingCallFails() {
        // Blocking, not suspending: withTimeout cannot end it, the clock does.
        val storing = StoringExecutor(Mode.KeepsWhatTheOriginSent)
        val report =
            run(100.milliseconds) {
                RequestExecutor { request ->
                    if (request.method == HttpMethod.Post) Thread.sleep(300)
                    storing.execute(request)
                }
            }
        assertEquals("did not finish within 100ms", detail(report, "sends-as-given"), report.toString())
    }

    @Test
    fun aCaseThatThrowsPastItsBudgetSaysItRanOver() {
        val storing = StoringExecutor(Mode.KeepsWhatTheOriginSent)
        val report =
            run(100.milliseconds) {
                RequestExecutor { request ->
                    if (request.method == HttpMethod.Post) {
                        Thread.sleep(300)
                        error("late")
                    }
                    storing.execute(request)
                }
            }
        val detail = detail(report, "sends-as-given")
        assertTrue(detail.startsWith("did not finish within 100ms; then "), report.toString())
    }

    @Test
    fun javaCallersSetTheBudgetWithAJavaDuration() {
        val report =
            try {
                ExecutorConformance.check(java.time.Duration.ofMillis(500)) {
                    SlowRetrying(StoringExecutor(Mode.KeepsWhatTheOriginSent))
                }
            } finally {
                closeRaws()
            }
        assertEquals("did not finish within 500ms", detail(report, "error-keeps-stored"), report.toString())
    }

    @Test
    fun aRetryingExecutorThatStoresA5xxIsStillCaught() {
        val report = run { SlowRetrying(StoringExecutor(Mode.StoresEveryStatus)) }
        assertEquals(
            "503: the cache-only read after it surfaced api_error (HTTP 503): the 503 replaced the stored copy; " +
                "500: the cache-only read after it surfaced api_error (HTTP 500): the 500 replaced the stored copy",
            detail(report, "error-keeps-stored"),
            report.toString(),
        )
    }

    @Test
    fun aRetryingExecutorThatDropsItsEntryOnAFailedAttemptIsStillCaught() {
        val report = run { SlowRetrying(StoringExecutor(Mode.DropsOnError)) }
        assertEquals(
            "503: the cache-only read after it missed: the 503 removed the stored copy, which a 5xx leaves alone; " +
                "500: the cache-only read after it missed: the 500 removed the stored copy, which a 5xx leaves alone",
            detail(report, "error-keeps-stored"),
            report.toString(),
        )
    }

    @Test
    fun anExecutorThatAnswersACacheOnlyReadWithAnotherBodyIsCaught() {
        // The same board, re-encoded at the same length (a tab for a space,
        // still valid JSON): a hit must be the stored copy whole.
        val report = run {
            val store = StoringExecutor(Mode.KeepsWhatTheOriginSent)
            RequestExecutor { request ->
                val response = store.execute(request)
                if (request.requestOptions[CachePolicy.Key] == CachePolicy.CacheOnly) {
                    val reencoded = response.body.decodeToString().replaceFirst(": ", ":\t").encodeToByteArray()
                    check(!reencoded.contentEquals(response.body)) { "the re-encoding changed nothing" }
                    ExecutorResponse(response.status, response.headers, reencoded)
                } else {
                    response
                }
            }
        }
        assertEquals(
            "the cache-only read after the first read came back with a body other than the one the server sent; " +
                "503: the cache-only read after it came back with a body other than the stored one; " +
                "500: the cache-only read after it came back with a body other than the stored one",
            detail(report, "error-keeps-stored"),
            report.toString(),
        )
    }

    @Test
    fun aClientsOwnUpdateIsSentOnceOnTheDefaultExecutor() {
        // The default stack returns a write's 3xx (it never follows one), and
        // a client on it maps the 302 to api_error with its request id.
        val report = run { default(it) }
        assertTrue(passed(report, "write-redirect-not-followed"), report.toString())
        assertTrue(passed(report, "redirected-read-whole"), report.toString())
        // It follows the read's same-origin 302, so every read is the target.
        assertEquals("three reads came back as the redirect or the target (200, 200, 200)", detail(report, "redirected-read-whole"))
        assertEquals("nothing stored: every cache-only read missed, before and after the 503 and the 500", detail(report, "error-keeps-stored"))
    }

    @Test
    fun theDefaultExecutorPassesEveryCase() {
        val report = run { default(it) }
        assertTrue(report.passed, report.toString())
        assertEquals(ExecutorConformance.cases, report.results.map { it.name })
        // The server saw the connection close, not merely its wait run out.
        assertTrue(detail(report, "cancellation").contains("the server saw the request closed"), report.toString())
    }

    @Test
    fun anExecutorThatRetriesEveryFailureIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val first = inner.execute(request)
                if (first.status >= 500) inner.execute(request) else first
            }
        }
        // The 504 answering only-if-cached is a failure status too, so it is resent.
        assertEquals(setOf("non-idempotent-once", "cache-miss"), failed(report), report.toString())
    }

    @Test
    fun anExecutorThatHonoursTheRequestsRetryPolicyAsGivenPasses() {
        // Sends each request on the default executor once, and retries it
        // itself as request.retryPolicy says, never consulting the operation.
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val policy = request.retryPolicy
                val once = ExecutorRequest(
                    request.operation, request.method, request.url, request.headers,
                    request.body, request.idempotent, request.requestOptions, RetryPolicy.NONE,
                )
                var response = inner.execute(once)
                var attempt = 1
                while (attempt < policy.maxAttempts && response.status in policy.retryOn) {
                    attempt++
                    response = inner.execute(once)
                }
                response
            }
        }
        assertTrue(report.passed, report.toString())
    }

    @Test
    fun anExecutorThatDropsHeadersIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                inner.execute(
                    ExecutorRequest(
                        request.operation, request.method, request.url, Headers.Empty,
                        request.body, request.idempotent, request.requestOptions,
                    ),
                )
            }
        }
        assertTrue("sends-as-given" in failed(report), report.toString())
    }

    @Test
    fun anExecutorThatSendsAClientsCacheOnlyReadTwiceIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                // Well behaved on the case's own /cached request; on the
                // client's cache-only read it reaches the server twice behind
                // one execute.
                if (request.headers["Cache-Control"] == "only-if-cached" && "/cached" !in request.url) {
                    runCatching { inner.execute(request) }
                }
                inner.execute(request)
            }
        }
        assertEquals(setOf("cache-miss"), failed(report), report.toString())
    }

    @Test
    fun anExecutorThatAddsAParameterToTheContentTypeIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val source = request.body?.source
                val body = if (source is RequestBody.Source.Bytes) {
                    RequestBody.bytes(source.bytes, request.body.contentType + "; charset=utf-8")
                } else {
                    request.body
                }
                inner.execute(
                    ExecutorRequest(
                        request.operation, request.method, request.url, request.headers,
                        body, request.idempotent, request.requestOptions, request.retryPolicy,
                    ),
                )
            }
        }
        assertTrue("sends-as-given" in failed(report), report.toString())
    }

    @Test
    fun anExecutorThatThrowsOnAPostAnswered503IsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val response = inner.execute(request)
                if (request.method == HttpMethod.Post && response.status == 503) {
                    throw IllegalStateException("service unavailable")
                }
                response
            }
        }
        assertTrue("non-idempotent-once" in failed(report), report.toString())
    }

    @Test
    fun anExecutorThatAppendsASecondUserAgentIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val doubled = Headers.build {
                    appendAll(request.headers)
                    append("User-Agent", "my-app/1.0")
                }
                inner.execute(
                    ExecutorRequest(
                        request.operation, request.method, request.url, doubled,
                        request.body, request.idempotent, request.requestOptions, request.retryPolicy,
                    ),
                )
            }
        }
        assertEquals(setOf("sends-as-given"), failed(report), report.toString())
    }

    @Test
    fun anExecutorThatReplacesTheUserAgentPasses() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val sdkToken = request.headers["User-Agent"]
                val replaced = Headers.build {
                    request.headers.forEach { name, values -> if (!name.equals("User-Agent", true)) appendAll(name, values) }
                    append("User-Agent", "MyApp/5.1 (Android 15) $sdkToken")
                }
                inner.execute(
                    ExecutorRequest(
                        request.operation, request.method, request.url, replaced,
                        request.body, request.idempotent, request.requestOptions, request.retryPolicy,
                    ),
                )
            }
        }
        assertTrue(report.passed, report.toString())
    }

    @Test
    fun anExecutorThatDeclaresProgressItNeverReportsIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            object : RequestExecutor {
                override val supportsUploadProgress = true
                override suspend fun execute(request: ExecutorRequest): ExecutorResponse {
                    val body = request.body ?: return inner.execute(request)
                    val silent = com.basecamp.fizzy.RequestBody.stream(body.contentType, body.length) { body.open() }
                    return inner.execute(
                        ExecutorRequest(
                            request.operation, request.method, request.url, request.headers,
                            silent, request.idempotent, request.requestOptions, request.retryPolicy,
                        ),
                    )
                }
            }
        }
        assertEquals(setOf("streaming-body"), failed(report), report.toString())
    }

    private fun withHeader(request: ExecutorRequest, name: String, value: String) = ExecutorRequest(
        request.operation, request.method, request.url,
        Headers.build { appendAll(request.headers); set(name, value) },
        request.body, request.idempotent, request.requestOptions, request.retryPolicy, request.skipAuth,
    )

    /**
     * Revalidates with its stored ETag; [resolve304] decides whether a 304
     * becomes the stored 200, and [flag] whether that 200 says notModified.
     */
    private fun revalidating(inner: RequestExecutor, resolve304: Boolean, flag: Boolean = false): RequestExecutor {
        val store = java.util.concurrent.ConcurrentHashMap<String, ExecutorResponse>()
        return RequestExecutor { request ->
            val stored = if (request.method.value == "GET") store[request.url] else null
            val etag = stored?.headers?.get("ETag")
            val response = inner.execute(if (etag != null) withHeader(request, "If-None-Match", etag) else request)
            when {
                response.status == 304 && stored != null && resolve304 ->
                    ExecutorResponse(stored.status, stored.headers, stored.body, stored.url, notModified = flag)
                response.status == 200 && response.headers["ETag"] != null -> response.also { store[request.url] = it }
                else -> response
            }
        }
    }

    @Test
    fun aPassThroughExecutorThatSendsNoValidatorsPassesRevalidation() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request -> inner.execute(request) }
        }
        assertTrue(report.passed, report.toString())
    }

    @Test
    fun aCachingExecutorThatResolvesItsOwn304Passes() {
        val report = run { baseUrl -> revalidating(default(baseUrl), resolve304 = true) }
        assertTrue(report.passed, report.toString())
        assertTrue(report.results.single { it.name == "revalidation" }.detail.contains("revalidated"), report.toString())
    }

    @Test
    fun aCachingExecutorThatFlagsItsRevalidationsPasses() {
        val report = run { baseUrl -> revalidating(default(baseUrl), resolve304 = true, flag = true) }
        assertTrue(report.passed, report.toString())
        assertTrue(report.results.single { it.name == "not-modified" }.detail.contains("flagged notModified"), report.toString())
        assertTrue(
            report.results.single { it.name == "not-modified-cache-only" }.detail.contains("network-only flagged"),
            report.toString(),
        )
    }

    @Test
    fun anExecutorThatFlagsACacheOnlyHitIsCaught() {
        // Honest on every ordinary and network-only GET; a warm cache-only
        // hit, which asked nothing of the origin, comes back flagged.
        val report = run { baseUrl ->
            val honest = revalidating(default(baseUrl), resolve304 = true, flag = true)
            val store = java.util.concurrent.ConcurrentHashMap<String, ExecutorResponse>()
            RequestExecutor { request ->
                val stored = if (request.requestOptions[CachePolicy.Key] == CachePolicy.CacheOnly) store[request.url] else null
                stored?.let { ExecutorResponse(it.status, it.headers, it.body, it.url, notModified = true) }
                    ?: honest.execute(request).also {
                        if (request.method == HttpMethod.Get && it.status == 200) store[request.url] = it
                    }
            }
        }
        // It keeps every GET 200, a Freshness: stale one too: read-your-writes.
        assertEquals(setOf("not-modified-cache-only", "read-your-writes"), failed(report), report.toString())
        assertTrue(
            report.results.single { it.name == "not-modified-cache-only" }.detail.contains("cache-only answer"),
            report.toString(),
        )
    }

    @Test
    fun anExecutorThatFlagsAStoredAnswerToA504IsCaught() {
        // Revalidates offline: sends its validator with only-if-cached, and
        // takes the 504 that answers it for a confirmation. The request
        // carried the ETag, but the origin never answered 304.
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            val store = java.util.concurrent.ConcurrentHashMap<String, ExecutorResponse>()
            RequestExecutor { request ->
                val stored = if (request.method == HttpMethod.Get) store[request.url] else null
                val sent = stored?.headers?.get("ETag")?.let { etag ->
                    withHeader(withHeader(request, "If-None-Match", etag), "Cache-Control", "only-if-cached")
                } ?: request
                val response = inner.execute(sent)
                when {
                    stored != null && response.status in setOf(304, 504) ->
                        ExecutorResponse(stored.status, stored.headers, stored.body, stored.url, notModified = true)
                    response.status == 200 && response.headers["ETag"] != null -> response.also { store[request.url] = it }
                    else -> response
                }
            }
        }
        assertTrue("not-modified" in failed(report), report.toString())
        assertTrue(report.results.single { it.name == "not-modified" }.detail.contains("not 304"), report.toString())
    }

    @Test
    fun anExecutorThatFlagsEveryNetworkOnlySuccessIsCaughtOnAChangedResource() {
        // Sends its stored validator, so the unchanged resource's network-only
        // probe gets a real 304; it flags the fresh 200 of a changed one too.
        val report = run { baseUrl ->
            val inner = revalidating(default(baseUrl), resolve304 = true, flag = true)
            RequestExecutor { request ->
                val response = inner.execute(request)
                if (request.requestOptions[CachePolicy.Key] == CachePolicy.NetworkOnly && response.status == 200) {
                    ExecutorResponse(response.status, response.headers, response.body, response.url, notModified = true)
                } else {
                    response
                }
            }
        }
        assertEquals(setOf("not-modified-cache-only"), failed(report), report.toString())
        assertTrue(detail(report, "not-modified-cache-only").contains("changed resource"), report.toString())
    }

    /**
     * Revalidates as [revalidating] does, flagging; on a network-only GET
     * answered with a fresh 200, revalidates the new representation at once,
     * within the same execute. [stale] returns the representation stored
     * before that execute, flagged, instead of the one just confirmed.
     */
    private fun fetchThenRevalidate(inner: RequestExecutor, stale: Boolean): RequestExecutor {
        val honest = revalidating(inner, resolve304 = true, flag = true)
        val previous = java.util.concurrent.ConcurrentHashMap<String, ExecutorResponse>()
        return RequestExecutor { request ->
            val before = previous[request.url]
            val first = honest.execute(request)
            val response = if (
                request.requestOptions[CachePolicy.Key] == CachePolicy.NetworkOnly &&
                first.status == 200 && !first.notModified
            ) {
                val again = honest.execute(request)
                if (stale && again.notModified && before != null) {
                    ExecutorResponse(before.status, before.headers, before.body, before.url, notModified = true)
                } else {
                    again
                }
            } else {
                first
            }
            if (request.method == HttpMethod.Get && response.status == 200) previous[request.url] = response
            response
        }
    }

    @Test
    fun anExecutorThatFetchesAChangedResourceAndRevalidatesItPasses() {
        val report = run { baseUrl -> fetchThenRevalidate(default(baseUrl), stale = false) }
        assertTrue(report.passed, report.toString())
        assertTrue(detail(report, "not-modified-cache-only").contains("304-confirmed 200 of its new body"), report.toString())
    }

    @Test
    fun anExecutorThatRevalidatesAChangedResourceButReturnsTheOldBodyIsCaught() {
        val report = run { baseUrl -> fetchThenRevalidate(default(baseUrl), stale = true) }
        assertEquals(setOf("not-modified-cache-only"), failed(report), report.toString())
        assertTrue(detail(report, "not-modified-cache-only").contains("changed resource"), report.toString())
        assertTrue(detail(report, "not-modified-cache-only").contains("not the stored 200"), report.toString())
    }

    @Test
    fun theDefaultExecutorNeverFlagsTheProbe() {
        // DefaultExecutor's execute sends on the stack without the ETag store,
        // with enableCache or without: nothing it returns was revalidated.
        for (cache in listOf(false, true)) {
            val report = run { baseUrl ->
                DefaultExecutor {
                    accessToken("conformance-token")
                    this.baseUrl = baseUrl
                    enableCache = cache
                }.also { defaults.add(it) }
            }
            assertTrue(report.passed, report.toString())
            assertTrue(
                report.results.single { it.name == "not-modified" }.detail.startsWith("no response flagged"),
                "enableCache=$cache: $report",
            )
        }
    }

    @Test
    fun anExecutorThatFlagsAFresh200IsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val response = inner.execute(request)
                if (request.method == HttpMethod.Get && response.status == 200) {
                    ExecutorResponse(response.status, response.headers, response.body, response.url, notModified = true)
                } else {
                    response
                }
            }
        }
        assertEquals(setOf("not-modified", "not-modified-cache-only"), failed(report), report.toString())
        assertTrue(report.results.single { it.name == "not-modified" }.detail.contains("If-None-Match"), report.toString())
    }

    @Test
    fun anExecutorThatFlagsAStoredAnswerWithoutAskingTheOriginIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            val store = java.util.concurrent.ConcurrentHashMap<String, ExecutorResponse>()
            RequestExecutor { request ->
                val stored = if (request.method == HttpMethod.Get) store[request.url] else null
                stored?.let { ExecutorResponse(it.status, it.headers, it.body, it.url, notModified = true) }
                    ?: inner.execute(request).also { if (it.status == 200 && it.headers["ETag"] != null) store[request.url] = it }
            }
        }
        // Its store also answers a networkOnly read, so the 5xx never reaches
        // the caller: error-keeps-stored catches that as well.
        assertEquals(
            setOf("not-modified", "not-modified-cache-only", "error-keeps-stored", "read-your-writes"),
            failed(report),
            report.toString(),
        )
        assertTrue(report.results.single { it.name == "not-modified" }.detail.contains("saw no request"), report.toString())
        assertTrue(detail(report, "error-keeps-stored").contains("the read answered 503 succeeded"), report.toString())
    }

    @Test
    fun anExecutorThatHandsBackTheRaw304IsCaught() {
        val report = run { baseUrl -> revalidating(default(baseUrl), resolve304 = false) }
        // It revalidates redirected-read-whole's stored target too, and hands
        // back that raw 304, which is neither the redirect nor the target.
        assertEquals(setOf("revalidation", "redirected-read-whole"), failed(report), report.toString())
        assertTrue(report.results.single { it.name == "revalidation" }.detail.contains("read 2 failed: Api"), report.toString())
        assertEquals(
            "read 2: returned 304 with Location missing, not the redirect the server sent; " +
                "read 3: returned 304 with Location missing, not the redirect the server sent",
            detail(report, "redirected-read-whole"),
            report.toString(),
        )
    }

    @Test
    fun anExecutorThatSwallowsCancellationIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                try {
                    inner.execute(request)
                } catch (e: kotlinx.coroutines.CancellationException) {
                    ExecutorResponse(499)
                }
            }
        }
        assertEquals(setOf("cancellation"), failed(report), report.toString())
    }

    @Test
    fun anExecutorThatDropsTheResponsesHeadersAndBodyIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request -> ExecutorResponse(inner.execute(request).status) }
        }
        assertTrue("sends-as-given" in failed(report), report.toString())
    }

    @Test
    fun anExecutorThatDropsTheResponseHeadersIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request -> inner.execute(request).let { ExecutorResponse(it.status, Headers.Empty, it.body) } }
        }
        assertTrue("sends-as-given" in failed(report), report.toString())
    }

    @Test
    fun anExecutorThatDropsTheResponseBodyIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request -> inner.execute(request).let { ExecutorResponse(it.status, it.headers) } }
        }
        assertTrue("sends-as-given" in failed(report), report.toString())
    }

    @Test
    fun anExecutorThatThrowsOnAnErrorStatusIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val response = inner.execute(request)
                if (response.status >= 400) error("HTTP ${response.status}") else response
            }
        }
        assertTrue("statuses-pass-through" in failed(report), report.toString())
        assertTrue("cache-miss" in failed(report), report.toString())
    }

    @Test
    fun anExecutorThatIgnoresCancellationIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request -> withContext(NonCancellable) { inner.execute(request) } }
        }
        assertEquals(setOf("cancellation"), failed(report), report.toString())
    }

    @Test
    fun errorsPassThroughRunsAfterCancellationAndPassesWhateverTheAppsExecutorDoes() {
        // The case checks the SDK side of the seam on an executor the suite
        // supplies: an app executor that breaks other cases does not fail it.
        assertEquals(
            ExecutorConformance.cases.indexOf("cancellation") + 1,
            ExecutorConformance.cases.indexOf("errors-pass-through"),
        )
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val response = inner.execute(request)
                if (response.status >= 400) error("HTTP ${response.status}") else response
            }
        }
        val case = report.results.single { it.name == "errors-pass-through" }
        assertTrue(case.passed, report.toString())
    }

    @Test
    fun anExecutorThatTruncatesAStreamIsCaught() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val body = request.body
                if (body != null && body.length != null && body.length!! > 1024) {
                    ExecutorResponse(200)
                } else {
                    inner.execute(request)
                }
            }
        }
        assertFalse(report.passed)
        assertTrue("streaming-body" in failed(report), report.toString())
    }

    // -- read-your-writes (README, "Read-your-writes tokens") --

    @Test
    fun theDefaultExecutorPassesReadYourWrites() {
        val report = run { baseUrl -> default(baseUrl) }
        assertTrue(passed(report, "read-your-writes"), report.toString())
    }

    @Test
    fun anExecutorThatDropsFreshAfterFailsReadYourWrites() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            RequestExecutor { request ->
                val response = inner.execute(request)
                val headers = Headers.build {
                    response.headers.entries().filterNot { it.key.equals("Fresh-After", ignoreCase = true) }
                        .forEach { (name, values) -> appendAll(name, values) }
                }
                ExecutorResponse(response.status, headers, response.body, response.url, response.notModified)
            }
        }
        assertFalse(passed(report, "read-your-writes"), report.toString())
        assertTrue(detail(report, "read-your-writes").startsWith("the read after the update carried Fresh-After []"), report.toString())
    }

    @Test
    fun anExecutorThatStoresAStaleReadFailsReadYourWrites() {
        val report = run { baseUrl ->
            val inner = default(baseUrl)
            val store = java.util.concurrent.ConcurrentHashMap<String, ExecutorResponse>()
            RequestExecutor { request ->
                val get = request.method == HttpMethod.Get
                if (get && request.requestOptions[CachePolicy.Key] == CachePolicy.CacheOnly) {
                    store[request.url] ?: throw ExecutorException.CacheMiss()
                } else {
                    inner.execute(request).also { if (get && it.status == 200) store[request.url] = it }
                }
            }
        }
        assertFalse(passed(report, "read-your-writes"), report.toString())
        assertTrue(detail(report, "read-your-writes").contains("Freshness: stale came back with the board"), report.toString())
    }

}
