package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.services.CreateBoardBody
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.engine.mock.respond
import io.ktor.client.plugins.api.createClientPlugin
import io.ktor.client.request.HttpRequestBuilder
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.encodedPath
import io.ktor.http.headersOf
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.cancellation.CancellationException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertSame
import kotlin.test.assertTrue

/**
 * Reactive reads and revalidated responses (basecamp-sdk SPEC.md §13
 * "Reactive reads", "Revalidated responses"): [FizzyClient.observe],
 * [FizzyClient.observePages] and [ExecutorResponse.notModified], ported from
 * basecamp-sdk's Kotlin ExecutorTest (#1143, #1156, #1165) onto Fizzy's boards.
 * basecamp-sdk's Kotlin SDK has no ETag store; the store cases are fizzy's,
 * after basecamp-sdk's Swift tests of the same rule.
 */
class ObserveTest {

    private val base = "https://fizzy.do"

    private val board = """{"id":"1","name":"B","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://x/1"}"""

    /** A one-board list body whose board is called [name]. */
    private fun boardsNamed(name: String) =
        """[{"id":"1","name":"""" + name + """","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://x/1"}]"""

    private val json = headersOf(HttpHeaders.ContentType, "application/json")

    private val boardsUrl = "$base/12345/boards.json"
    private val page2 = "$base/12345/boards.json?page=2"

    /** A scripted executor: records every request and answers from [answer]. */
    private class Recording(val answer: suspend (ExecutorRequest, Int) -> ExecutorResponse) : RequestExecutor {
        val requests = mutableListOf<ExecutorRequest>()
        override suspend fun execute(request: ExecutorRequest): ExecutorResponse {
            requests.add(request)
            return answer(request, requests.size)
        }
    }

    /** Hooks that keep every [RequestResult] onRequestEnd reports. */
    private class Ends : FizzyHooks {
        val results = mutableListOf<RequestResult>()
        override fun onRequestEnd(info: RequestInfo, result: RequestResult) { results.add(result) }
    }

    private fun client(executor: RequestExecutor, block: FizzyClientBuilder.() -> Unit = {}): FizzyClient = FizzyClient {
        baseUrl = base
        this.executor = executor
        block()
    }

    private fun status(code: Int, body: String = "") = ExecutorResponse(code, json, body.encodeToByteArray())

    private fun revalidated(body: String) = ExecutorResponse(200, json, body.encodeToByteArray(), notModified = true)

    private val ExecutorRequest.cacheOnly: Boolean get() = requestOptions[CachePolicy.Key] == CachePolicy.CacheOnly

    // -- The flag on the request hooks --

    @Test
    fun aGetAnsweredWithARevalidatedResponseEndsFromCache() = runTest {
        val ends = Ends()
        val ex = Recording { r, _ ->
            if (r.method == HttpMethod.Get) {
                ExecutorResponse(200, json, "[$board]".encodeToByteArray(), notModified = true)
            } else {
                ExecutorResponse(201, json, board.encodeToByteArray(), notModified = true)
            }
        }
        val account = client(ex) { hooks = ends }.forAccount("12345")
        account.boards.list()
        account.boards.create(CreateBoardBody(name = "B"))
        // Read on a GET only: the POST's flag is ignored.
        assertEquals(listOf(true, false), ends.results.map { it.fromCache })
    }

    @Test
    fun aGetWithoutTheFlagEndsFresh() = runTest {
        val ends = Ends()
        val ex = Recording { _, _ -> status(200, "[$board]") }
        client(ex) { hooks = ends }.forAccount("12345").boards.list()
        assertEquals(listOf(false), ends.results.map { it.fromCache })
    }

    @Test
    fun theFlagIsIgnoredOffA2xxAndAReturned304StaysAnApiError() = runTest {
        for (code in listOf(304, 404, 500)) {
            val ends = Ends()
            val ex = Recording { _, _ -> ExecutorResponse(code, json, ByteArray(0), notModified = true) }
            val e = assertFailsWith<FizzyException>("$code") {
                client(ex) { hooks = ends; enableRetry = false }.forAccount("12345").boards.list()
            }
            if (code != 404) assertEquals(FizzyException.CODE_API, e.code, "$code")
            assertEquals(listOf(false), ends.results.map { it.fromCache }, "$code")
        }
    }

    @Test
    fun theFourArgumentConstructorLeavesTheFlagFalse() {
        assertFalse(ExecutorResponse(200, json, ByteArray(0), null).notModified)
        assertFalse(ExecutorResponse(200).notModified)
    }

    // -- observe over an app executor --

    /** A fake app cache: answers a CacheOnly read from [cached], or misses. */
    private fun caching(cached: String?, network: suspend () -> ExecutorResponse) = Recording { r, _ ->
        if (r.cacheOnly) {
            check(r.headers[HttpHeaders.CacheControl] == "only-if-cached")
            if (cached == null) throw ExecutorException.CacheMiss() else status(200, cached)
        } else {
            network()
        }
    }

    @Test
    fun observeEmitsCacheThenNetworkOnAHit() = runTest {
        val ex = caching("[$board]") { status(200, "[$board,$board]") }
        val c = client(ex)
        val seen = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()

        assertEquals(listOf(ObservedSource.Cache, ObservedSource.Network), seen.map { it.source })
        assertEquals(listOf(1, 2), seen.map { it.value.size })
        assertEquals(2, ex.requests.size)
        assertEquals(CachePolicy.NetworkOnly, ex.requests[1].requestOptions[CachePolicy.Key])
        assertEquals("no-cache", ex.requests[1].headers[HttpHeaders.CacheControl])
    }

    @Test
    fun theNetworkPassFillsAnExecutorCacheForTheNextObserve() = runTest {
        // A cache that stores only what a networkOnly read brings back, and
        // answers cacheOnly from storage; a default read stores nothing.
        val store = mutableMapOf<String, String>()
        val ex = Recording { r, _ ->
            when (r.requestOptions[CachePolicy.Key]) {
                CachePolicy.CacheOnly -> store[r.url]?.let { status(200, it) }
                    ?: throw ExecutorException.CacheMiss("nothing stored")
                CachePolicy.NetworkOnly -> "[$board]".also { store[r.url] = it }.let { status(200, it) }
                else -> status(200, "[$board]")
            }
        }
        val c = client(ex)
        val read: suspend (RequestOptions) -> List<*> = { o -> c.forAccount("12345").boards.list(requestOptions = o) }

        assertEquals(listOf(ObservedSource.Network), c.observe(read = read).toList().map { it.source })
        assertEquals(listOf(ObservedSource.Cache, ObservedSource.Network), c.observe(read = read).toList().map { it.source })
    }

    @Test
    fun observeEmitsOnlyTheNetworkOnAMiss() = runTest {
        val ex = caching(null) { status(200, "[$board]") }
        val c = client(ex)
        val seen = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(ObservedSource.Network), seen.map { it.source })
        assertEquals(2, ex.requests.size)
    }

    @Test
    fun observeKeepsTheCachedEmissionWhenTheNetworkFails() = runTest {
        val boom = IllegalStateException("offline")
        val ex = caching("[$board]") { throw boom }
        val c = client(ex)
        val seen = mutableListOf<Observed<*>>()
        val e = assertFailsWith<IllegalStateException> {
            c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.collect { seen.add(it) }
        }
        assertSame(boom, e)
        assertEquals(listOf(ObservedSource.Cache), seen.map { it.source })
    }

    @Test
    fun observePropagatesCancellation() = runTest {
        val ex = caching("[$board]") { throw CancellationException("stop") }
        val c = client(ex)
        assertFailsWith<CancellationException> {
            c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        }
    }

    @Test
    fun aTimeoutInsideTheCacheReadIsACacheErrorNotTheCollectorsCancellation() = runTest {
        // The read's own withTimeout ends the cache pass with a
        // CancellationException while the collector stays active: no cache
        // emission, and the network pass still runs.
        val ex = Recording { r, _ -> if (r.cacheOnly) awaitCancellation() else status(200, "[$board]") }
        val c = client(ex)
        val seen = c.observe { o ->
            // Bounded on the cache pass only: runTest's virtual clock would
            // also expire a bound on the network pass, whose answer comes
            // back on another dispatcher.
            if (o[CachePolicy.Key] == CachePolicy.CacheOnly) {
                withTimeout(1_000) { c.forAccount("12345").boards.list(requestOptions = o) }
            } else {
                c.forAccount("12345").boards.list(requestOptions = o)
            }
        }.toList()
        assertEquals(listOf(ObservedSource.Network), seen.map { it.source })
        assertEquals(listOf(CachePolicy.CacheOnly, CachePolicy.NetworkOnly), ex.requests.map { it.requestOptions[CachePolicy.Key] })
    }

    @Test
    fun cancellingObserveDuringTheCachePassCancelsItAndSendsNothingMore() = runTest {
        val started = CompletableDeferred<Unit>()
        var cancelled = false
        val ex = Recording { r, _ ->
            check(r.cacheOnly) { "the network pass ran after the collector was cancelled" }
            started.complete(Unit)
            try {
                awaitCancellation()
            } catch (e: CancellationException) {
                cancelled = true
                throw e
            }
        }
        val c = client(ex)
        val job = launch { c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.collect { } }
        started.await()
        job.cancelAndJoin()
        assertTrue(cancelled, "the cache read was cancelled")
        assertTrue(job.isCancelled)
        assertEquals(1, ex.requests.size)
    }

    @Test
    fun cancellingObserveCancelsTheReadInFlight() = runTest {
        val started = CompletableDeferred<Unit>()
        var cancelled = false
        val ex = Recording { r, _ ->
            if (r.cacheOnly) throw ExecutorException.CacheMiss()
            started.complete(Unit)
            try {
                awaitCancellation()
            } catch (e: CancellationException) {
                cancelled = true
                throw e
            }
        }
        val c = client(ex)
        val job = launch { c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.collect { } }
        started.await()
        job.cancelAndJoin()
        assertTrue(cancelled, "the executor's read was cancelled")
        assertTrue(job.isCancelled)
    }

    @Test
    fun observeWithoutAnExecutorOrStoreMakesOnlyTheNetworkPass() = runTest {
        var calls = 0
        val c = FizzyClient {
            accessToken("t")
            baseUrl = base
            engine = MockEngine { request ->
                calls++
                assertEquals("no-cache", request.headers[HttpHeaders.CacheControl])
                respond("[$board]", HttpStatusCode.OK, json)
            }
        }
        val seen = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(ObservedSource.Network), seen.map { it.source })
        assertEquals(listOf(false), seen.map { it.notModified })
        assertEquals(1, calls)
    }

    // -- notModified under an app executor --

    /** Answers a cache-only read from the cache, and every other GET with [network] at request n. */
    private fun revalidating(network: (Int) -> ExecutorResponse) = Recording { r, n ->
        if (r.cacheOnly) status(200, "[$board]") else network(n)
    }

    @Test
    fun observeMarksTheNetworkEmissionNotModifiedWhenTheExecutorRevalidated() = runTest {
        val c = client(revalidating { revalidated("[$board]") })
        val seen = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(ObservedSource.Cache, ObservedSource.Network), seen.map { it.source })
        assertEquals(listOf(false, true), seen.map { it.notModified })
    }

    @Test
    fun observeLeavesNotModifiedFalseForAFreshAnswer() = runTest {
        val c = client(revalidating { status(200, "[$board]") })
        val seen = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(false, false), seen.map { it.notModified })
    }

    @Test
    fun oneFreshGetAmongRevalidatedOnesLeavesNotModifiedFalse() = runTest {
        // Requests 1 and 2 are the cache pass; 3 and 4 the network pass.
        for (fresh in listOf(3, 4)) {
            val c = client(revalidating { n -> if (n == fresh) status(200, "[$board]") else revalidated("[$board]") })
            val account = c.forAccount("12345")
            val seen = c.observe { o ->
                account.boards.list(requestOptions = o)
                account.boards.list(requestOptions = o)
            }.toList()
            assertEquals(false, seen.last().notModified, "fresh at $fresh")
        }
        val c = client(revalidating { revalidated("[$board]") })
        val account = c.forAccount("12345")
        val seen = c.observe { o ->
            account.boards.list(requestOptions = o)
            account.boards.list(requestOptions = o)
        }.toList()
        assertTrue(seen.last().notModified)
    }

    @Test
    fun aClientTheExecutorUsesInsideExecuteDoesNotCountTowardTheOuterPass() = runTest {
        // The executor's own lookup through another executor-backed client is
        // a fresh GET; what the pass counts is the flagged response it returns.
        val inner = client(Recording { _, _ -> status(200, "[$board]") })
        val c = client(
            Recording { r, _ ->
                if (r.cacheOnly) {
                    status(200, "[$board]")
                } else {
                    inner.forAccount("12345").boards.list()
                    revalidated("[$board]")
                }
            },
        )
        val seen = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(false, true), seen.map { it.notModified })
    }

    @Test
    fun aStoreClientTheExecutorUsesInsideExecuteDoesNotCountEither() = runTest {
        // The same through fizzy's default stack: the inner store client's GET
        // comes back fresh, a 200 with a new ETag, and records nothing into the
        // outer pass, which counts only the flagged response the executor returns.
        var version = 0
        val inner = storeClient { ok("[$board]", HttpHeaders.ETag to "\"v${++version}\"") }
        val c = client(
            Recording { r, _ ->
                if (r.cacheOnly) {
                    status(200, "[$board]")
                } else {
                    inner.forAccount("12345").boards.list()
                    revalidated("[$board]")
                }
            },
        )
        val seen = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(false, true), seen.map { it.notModified })
        assertEquals(1, version, "the inner client sent its GET")
    }

    @Test
    fun aGetTheReadTimesOutAndFallsBackFromMakesTheNetworkEmissionNotNotModified() = runTest {
        // The read's own withTimeoutOrNull cancels the second GET and falls
        // back: that value is not the cached one, whatever the first GET said.
        val c = client(
            Recording { r, _ ->
                when {
                    r.cacheOnly -> status(200, "[$board]")
                    "/99999/" in r.url -> awaitCancellation()
                    else -> revalidated("[$board]")
                }
            },
        )
        val seen = c.observe { o ->
            val first = c.forAccount("12345").boards.list(requestOptions = o)
            val second = withTimeoutOrNull(1_000) { c.forAccount("99999").boards.list(requestOptions = o) }
            first.size to (second?.size ?: -1)
        }.toList()
        assertEquals(1 to -1, seen.last().value)
        assertEquals(listOf(false, false), seen.map { it.notModified })
    }

    @Test
    fun aNetworkPassThatSendsNothingIsNotNotModified() = runTest {
        val c = client(revalidating { revalidated("[$board]") })
        val seen = c.observe { 42 }.toList()
        assertEquals(ObservedSource.Network, seen.last().source)
        assertFalse(seen.last().notModified)
    }

    // -- notModified over the SDK's ETag store (fizzy's own) --

    private fun MockRequestHandleScope.ok(body: String, vararg headers: Pair<String, String>): HttpResponseData =
        respond(body, HttpStatusCode.OK, headersOf(*(listOf(HttpHeaders.ContentType to "application/json") + headers)
            .map { it.first to listOf(it.second) }.toTypedArray()))

    private fun MockRequestHandleScope.respondStatus(code: Int, vararg headers: Pair<String, String>): HttpResponseData =
        respond("", HttpStatusCode.fromValue(code), headersOf(*headers.map { it.first to listOf(it.second) }.toTypedArray()))

    /** A default-stack client with the ETag store over [answer]; [seen] keeps every request. */
    private fun storeClient(
        seen: MutableList<HttpRequestData> = mutableListOf(),
        answer: MockRequestHandleScope.(HttpRequestData) -> HttpResponseData,
    ): FizzyClient = FizzyClient(
        BearerAuth(StaticTokenProvider("token-a")),
        FizzyConfig(baseUrl = base, enableCache = true, enableRetry = false),
        NoopHooks, null,
        HttpClient(MockEngine { request -> seen += request; answer(request) }),
    )

    /** 304 to the stored validator, else 200 with [name] and that ETag. */
    private fun MockRequestHandleScope.validating(request: HttpRequestData, name: String = "Stored"): HttpResponseData =
        if (request.headers[HttpHeaders.IfNoneMatch] == "\"v1\"") respondStatus(304, HttpHeaders.ETag to "\"v1\"")
        else ok(boardsNamed(name), HttpHeaders.ETag to "\"v1\"")

    @Test
    fun overTheStoreA304MakesTheNetworkEmissionNotModified() = runTest {
        val seen = mutableListOf<HttpRequestData>()
        val c = storeClient(seen) { validating(it) }
        c.forAccount("12345").boards.list()

        val emitted = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(ObservedSource.Cache, ObservedSource.Network), emitted.map { it.source })
        assertEquals(listOf("Stored", "Stored"), emitted.map { it.value.single().name })
        assertEquals(listOf(false, true), emitted.map { it.notModified })
        // The cache pass sent nothing; the network pass revalidated, no-cache.
        assertEquals(2, seen.size)
        assertEquals("\"v1\"", seen.last().headers[HttpHeaders.IfNoneMatch])
        assertEquals("no-cache", seen.last().headers[HttpHeaders.CacheControl])
    }

    @Test
    fun aGetTheAuthStrategyMakesOnAnotherClientDoesNotCountTowardThePass() = runTest {
        // The strategy's token lookup is a fresh GET on another store client;
        // the outer GET is a genuine 304. Only the outer GET is the pass's.
        var version = 0
        val inner = storeClient { ok("[$board]", HttpHeaders.ETag to "\"t${++version}\"") }
        val auth = object : AuthStrategy {
            override suspend fun authenticate(request: HttpRequestBuilder) {
                inner.forAccount("12345").boards.list()
                request.headers[HttpHeaders.Authorization] = "Bearer token-a"
            }
        }
        val seen = mutableListOf<HttpRequestData>()
        val c = FizzyClient(
            auth,
            FizzyConfig(baseUrl = base, enableCache = true, enableRetry = false),
            NoopHooks, null,
            HttpClient(MockEngine { request -> seen += request; validating(request) }),
        )
        c.forAccount("12345").boards.list()
        val before = version

        val emitted = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(false, true), emitted.map { it.notModified })
        assertTrue(version > before, "the strategy sent its GET during the observation")
        assertEquals("\"v1\"", seen.last().headers[HttpHeaders.IfNoneMatch], "the outer GET revalidated")
    }

    @Test
    fun overTheStoreAFresh200LeavesNotModifiedFalse() = runTest {
        var changed = false
        val c = storeClient { if (changed) ok(boardsNamed("New"), HttpHeaders.ETag to "\"v2\"") else validating(it) }
        c.forAccount("12345").boards.list()
        changed = true

        val emitted = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf("Stored", "New"), emitted.map { it.value.single().name })
        assertEquals(listOf(false, false), emitted.map { it.notModified })
    }

    @Test
    fun overAnEmptyStoreThereIsOneFreshNetworkEmission() = runTest {
        val seen = mutableListOf<HttpRequestData>()
        val c = storeClient(seen) { validating(it) }
        val emitted = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(ObservedSource.Network), emitted.map { it.source })
        assertEquals(listOf(false), emitted.map { it.notModified })
        assertEquals(1, seen.size, "the cache-pass miss sent nothing")
    }

    @Test
    fun overTheStoreOneFreshOrFailedGetAmongRevalidatedOnesLeavesNotModifiedFalse() = runTest {
        for (other in listOf(200, 500)) {
            val c = storeClient { request ->
                when {
                    !request.url.encodedPath.startsWith("/777/") -> validating(request)
                    other == 200 -> ok("[$board]")
                    else -> respondStatus(500)
                }
            }
            c.forAccount("12345").boards.list()
            val emitted = c.observe { o ->
                c.forAccount("12345").boards.list(requestOptions = o)
                runCatching { c.forAccount("777").boards.list(requestOptions = o) }.isSuccess
            }.toList()
            assertEquals(other == 200, emitted.last().value, "other=$other")
            assertFalse(emitted.last().notModified, "other=$other")
        }
    }

    @Test
    fun aCacheOnlyAnswerInTheNetworkPassIsNotARevalidation() = runTest {
        // The read's own cache-only call is answered from the store without
        // asking the origin: nothing confirmed it, so the pass stays fresh.
        val c = storeClient { validating(it) }
        c.forAccount("12345").boards.list()
        val cacheOnly = RequestOptions.with(CachePolicy.Key, CachePolicy.CacheOnly)
        val emitted = c.observe { o ->
            c.forAccount("12345").boards.list(requestOptions = o)
            c.forAccount("12345").boards.list(requestOptions = cacheOnly)
        }.toList()
        assertEquals(listOf(false, false), emitted.map { it.notModified })
    }

    @Test
    fun overTheStoreACaughtTransportFailureAmongRevalidatedGetsLeavesNotModifiedFalse() = runTest {
        // A GET that throws before any response (the connection failed) is a
        // failed GET: the read falls back, so its value is not the cached one.
        val c = storeClient { request ->
            if (request.url.encodedPath.startsWith("/777/")) throw IllegalStateException("connection reset")
            validating(request)
        }
        c.forAccount("12345").boards.list()
        val emitted = c.observe { o ->
            c.forAccount("12345").boards.list(requestOptions = o)
            runCatching { c.forAccount("777").boards.list(requestOptions = o) }.isSuccess
        }.toList()
        assertEquals(false, emitted.last().value)
        assertFalse(emitted.last().notModified)
    }

    @Test
    fun overTheStoreACacheOnlyContinuationPageInTheNetworkWalkIsNotARevalidation() = runTest {
        val c = storeClient { request ->
            when {
                request.headers[HttpHeaders.IfNoneMatch] == "\"v1\"" -> respondStatus(304, HttpHeaders.ETag to "\"v1\"")
                request.url.parameters["page"] == "2" -> ok(boardsNamed("P2"), HttpHeaders.ETag to "\"v1\"")
                else -> ok(boardsNamed("P1"), HttpHeaders.ETag to "\"v1\"", "Link" to "<$page2>; rel=\"next\"")
            }
        }
        val cacheOnly = RequestOptions.with(CachePolicy.Key, CachePolicy.CacheOnly)
        fun walk(pageTwo: (RequestOptions) -> RequestOptions) = c.observePages { continuation, o ->
            c.forAccount("12345").boards.listPage(
                continuation = continuation,
                requestOptions = if (continuation == null) o else pageTwo(o),
            )
        }
        walk { it }.toList()

        // Both pages revalidated: not modified. Page 2 answered cache-only: fresh.
        assertEquals(listOf(false, true), walk { it }.toList().map { it.notModified })
        val mixed = walk { cacheOnly }.toList()
        assertEquals(listOf(2, 2), mixed.map { it.pages.size })
        assertEquals(listOf(false, false), mixed.map { it.notModified })
    }

    @Test
    fun aRedirected304IsNotARevalidation() = runTest {
        // A redirected answer is never answered from fizzy's store (#280), so
        // its 304 is no revalidation. Two ways to be redirected: a same-origin
        // 302 the SDK follows, and an app plugin that moves the request
        // beneath the SDK.
        for (how in listOf("302", "plugin")) {
            val ends = Ends()
            var redirecting = false
            val engine = MockEngine { request ->
                val onBoards = request.url.encodedPath == "/12345/boards.json"
                when {
                    redirecting && how == "302" && onBoards -> respondStatus(302, HttpHeaders.Location to "$base/12345/moved.json")
                    // A 304 to the redirected hop, whatever it carried.
                    redirecting -> respondStatus(304, HttpHeaders.ETag to "\"v1\"")
                    else -> validating(request)
                }
            }
            val http = HttpClient(engine) {
                install(createClientPlugin("Mover") {
                    onRequest { request, _ -> if (redirecting && how == "plugin") request.url.encodedPath = "/12345/moved.json" }
                })
            }
            val c = FizzyClient(
                BearerAuth(StaticTokenProvider("token-a")),
                FizzyConfig(baseUrl = base, enableCache = true, enableRetry = false), ends, null, http,
            )
            c.forAccount("12345").boards.list()
            redirecting = true

            // The raw 304 is the caller's api_error, and the hook reports it fresh.
            val e = assertFailsWith<FizzyException>(how) { c.forAccount("12345").boards.list() }
            assertEquals(FizzyException.CODE_API, e.code, how)
            assertEquals(listOf(false, false), ends.results.map { it.fromCache }, how)

            // And an observe pass whose read survives it is not notModified.
            val emitted = c.observe { o -> runCatching { c.forAccount("12345").boards.list(requestOptions = o) }.isSuccess }.toList()
            assertEquals(ObservedSource.Network, emitted.last().source, how)
            assertEquals(false, emitted.last().value, how)
            assertFalse(emitted.last().notModified, how)
        }
    }

    @Test
    fun theDefaultStackWithoutTheStoreNeverMarksNotModified() = runTest {
        val c = FizzyClient {
            accessToken("t")
            baseUrl = base
            engine = MockEngine { respond("[$board]", HttpStatusCode.OK, json) }
        }
        val seen = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(false), seen.map { it.notModified })
    }

    @Test
    fun observePagesOverTheStoreIsNotModifiedWhenEveryPageRevalidated() = runTest {
        var freshPage2 = false
        val c = storeClient { request ->
            val second = request.url.parameters["page"] == "2"
            val etag = if (second) "\"p2\"" else "\"p1\""
            when {
                second && freshPage2 -> ok("[$board]", HttpHeaders.ETag to "\"p2b\"")
                request.headers[HttpHeaders.IfNoneMatch] == etag -> respondStatus(304, HttpHeaders.ETag to etag)
                second -> ok("[$board]", HttpHeaders.ETag to etag)
                else -> ok("[$board]", HttpHeaders.ETag to etag, HttpHeaders.Link to "<$page2>; rel=\"next\"")
            }
        }
        c.forAccount("12345").boards.list()

        val walked = c.observeBoardPages().toList()
        assertEquals(listOf(ObservedSource.Cache, ObservedSource.Network), walked.map { it.source })
        assertEquals(listOf(2, 2), walked.map { it.pages.size })
        assertEquals(listOf(true, true), walked.map { it.complete })
        assertEquals(listOf(false, true), walked.map { it.notModified })

        freshPage2 = true
        assertEquals(listOf(false, false), c.observeBoardPages().toList().map { it.notModified })
    }

    // -- observePages --

    private fun firstPage(next: String?) = ExecutorResponse(
        200,
        Headers.build { appendAll(json); if (next != null) append("Link", "<$next>; rel=\"next\"") },
        "[$board]".encodeToByteArray(),
    )

    private fun FizzyClient.observeBoardPages() =
        observePages { continuation, o -> forAccount("12345").boards.listPage(continuation = continuation, requestOptions = o) }

    @Test
    fun observePagesEmitsTheCachedPrefixThenTheWholeNetworkWalk() = runTest {
        val ex = Recording { r, _ ->
            when {
                r.url == page2 && r.cacheOnly -> throw ExecutorException.CacheMiss()
                r.url == page2 -> status(200, "[$board,$board]")
                else -> firstPage(page2)
            }
        }
        val seen = client(ex).observeBoardPages().toList()

        assertEquals(listOf(ObservedSource.Cache, ObservedSource.Network), seen.map { it.source })
        assertEquals(1, seen[0].pages.size)
        assertFalse(seen[0].complete)
        assertEquals(page2, seen[0].pages[0].next)
        assertEquals(listOf(1, 2), seen[1].pages.map { it.items.size })
        assertTrue(seen[1].complete)
        assertEquals(
            listOf(CachePolicy.CacheOnly, CachePolicy.CacheOnly, CachePolicy.NetworkOnly, CachePolicy.NetworkOnly),
            ex.requests.map { it.requestOptions[CachePolicy.Key] },
        )
        assertEquals(listOf(boardsUrl, page2, boardsUrl, page2), ex.requests.map { it.url })
    }

    @Test
    fun observePagesMarksAFullyCachedListComplete() = runTest {
        val ex = Recording { r, _ -> if (r.url == page2) status(200, "[$board]") else firstPage(page2) }
        val seen = client(ex).observeBoardPages().toList()
        assertEquals(listOf(true, true), seen.map { it.complete })
        assertEquals(listOf(2, 2), seen.map { it.pages.size })
    }

    @Test
    fun observePagesEmitsOnlyTheNetworkWhenTheFirstPageMisses() = runTest {
        val ex = Recording { r, _ -> if (r.cacheOnly) throw ExecutorException.CacheMiss() else firstPage(null) }
        val seen = client(ex).observeBoardPages().toList()
        assertEquals(listOf(ObservedSource.Network), seen.map { it.source })
        assertEquals(2, ex.requests.size)
    }

    @Test
    fun observePagesWithoutAStoreOrExecutorMakesOnlyTheNetworkPass() = runTest {
        var calls = 0
        val c = FizzyClient {
            accessToken("t")
            baseUrl = base
            engine = MockEngine { request ->
                calls++
                assertEquals("no-cache", request.headers[HttpHeaders.CacheControl])
                val headers = Headers.build { appendAll(json); if (calls == 1) append("Link", "<$page2>; rel=\"next\"") }
                respond("[$board]", HttpStatusCode.OK, headers)
            }
        }
        val seen = c.observeBoardPages().toList()
        assertEquals(listOf(ObservedSource.Network), seen.map { it.source })
        assertEquals(2, seen[0].pages.size)
        assertTrue(seen[0].complete)
        assertEquals(2, calls)
    }

    /** A two-page list, page 1 linking to page 2, on the default stack under [cap]. */
    private suspend fun networkWalkUnderCap(cap: Int): Pair<ObservedPages<*>, Int> {
        var calls = 0
        val c = FizzyClient(
            BearerAuth(StaticTokenProvider("t")),
            FizzyConfig(baseUrl = base, maxPages = cap),
            NoopHooks,
            MockEngine {
                calls++
                val headers = Headers.build { appendAll(json); if (calls == 1) append("Link", "<$page2>; rel=\"next\"") }
                respond("[$board]", HttpStatusCode.OK, headers)
            },
            null,
        )
        return c.observeBoardPages().toList().single() to calls
    }

    @Test
    fun observePagesNetworkEmissionIsIncompleteWhenTheMaxPagesCapLeavesANextPage() = runTest {
        // Complete means the list was read to its end (§8 truncation): a caller
        // reconciling deletions on it must not drop what page 2 holds. A cap
        // below one still reads the first page.
        for (cap in listOf(0, 1)) {
            val (seen, calls) = networkWalkUnderCap(cap)
            assertEquals(1, calls, "cap=$cap")
            assertEquals(page2, seen.pages.single().next, "cap=$cap")
            assertFalse(seen.complete, "cap=$cap")
        }
    }

    @Test
    fun observePagesNetworkEmissionIsCompleteWhenTheWalkReachesTheLastPage() = runTest {
        for (cap in listOf(2, 3)) {
            val (seen, calls) = networkWalkUnderCap(cap)
            assertEquals(2, calls, "cap=$cap")
            assertEquals(listOf(page2, null), seen.pages.map { it.next }, "cap=$cap")
            assertTrue(seen.complete, "cap=$cap")
        }
    }

    @Test
    fun observePagesKeepsTheCachedEmissionWhenTheNetworkFails() = runTest {
        val boom = IllegalStateException("offline")
        val ex = Recording { r, _ -> if (r.cacheOnly) firstPage(null) else throw boom }
        val seen = mutableListOf<ObservedPages<*>>()
        val e = assertFailsWith<IllegalStateException> { client(ex).observeBoardPages().collect { seen.add(it) } }
        assertSame(boom, e)
        assertEquals(listOf(ObservedSource.Cache), seen.map { it.source })
    }

    @Test
    fun observePagesMarksTheNetworkWalkNotModifiedWhenEveryPageRevalidated() = runTest {
        val ex = Recording { r, _ ->
            val page = if (r.url == page2) status(200, "[$board]") else firstPage(page2)
            if (r.cacheOnly) page else ExecutorResponse(page.status, page.headers, page.body, notModified = true)
        }
        val seen = client(ex).observeBoardPages().toList()
        assertEquals(listOf(ObservedSource.Cache, ObservedSource.Network), seen.map { it.source })
        assertEquals(listOf(false, true), seen.map { it.notModified })
    }

    @Test
    fun observePagesLeavesNotModifiedFalseWhenAnyPageIsFresh() = runTest {
        for (freshUrl in listOf(boardsUrl, page2)) {
            val ex = Recording { r, _ ->
                val page = if (r.url == page2) status(200, "[$board]") else firstPage(page2)
                if (r.cacheOnly || r.url == freshUrl) page else ExecutorResponse(page.status, page.headers, page.body, notModified = true)
            }
            val seen = client(ex).observeBoardPages().toList()
            assertEquals(listOf(false, false), seen.map { it.notModified }, "fresh: $freshUrl")
        }
    }

    @Test
    fun observePagesKeepsTheCachedPrefixWhenAPageTimesOutInsideTheRead() = runTest {
        // Page 2's cache read hits the read's own withTimeout: the cache pass
        // stops there and emits page 1, then the network pass runs.
        val ex = Recording { r, _ ->
            when {
                r.url == page2 && r.cacheOnly -> awaitCancellation()
                r.url == page2 -> status(200, "[$board,$board]")
                else -> firstPage(page2)
            }
        }
        val c = client(ex)
        val seen = c.observePages { continuation, o ->
            // Bounded on page 2's cache read only, as above: page 1's answer
            // also comes back on another dispatcher.
            if (o[CachePolicy.Key] == CachePolicy.CacheOnly && continuation != null) {
                withTimeout(1_000) { c.forAccount("12345").boards.listPage(continuation = continuation, requestOptions = o) }
            } else {
                c.forAccount("12345").boards.listPage(continuation = continuation, requestOptions = o)
            }
        }.toList()
        assertEquals(listOf(ObservedSource.Cache, ObservedSource.Network), seen.map { it.source })
        assertEquals(1, seen[0].pages.size)
        assertFalse(seen[0].complete)
        assertEquals(listOf(1, 2), seen[1].pages.map { it.items.size })
    }

    @Test
    fun cancellingObservePagesCancelsTheReadInFlight() = runTest {
        val started = CompletableDeferred<Unit>()
        var cancelled = false
        val ex = Recording { r, _ ->
            if (r.cacheOnly) throw ExecutorException.CacheMiss()
            started.complete(Unit)
            try {
                awaitCancellation()
            } catch (e: CancellationException) {
                cancelled = true
                throw e
            }
        }
        val job = launch { client(ex).observeBoardPages().collect { } }
        started.await()
        job.cancelAndJoin()
        assertTrue(cancelled, "the executor's read was cancelled")
        assertTrue(job.isCancelled)
    }
    // -- An Error from the cache pass (an app executor's NotImplementedError) --

    @Test
    fun anErrorFromTheCacheReadIsACacheErrorAndTheNetworkPassStillRuns() = runTest {
        // A selectively implemented executor: no cache, so CacheOnly is TODO().
        val ex = Recording { r, _ -> if (r.cacheOnly) TODO("no cache") else status(200, "[$board]") }
        val c = client(ex)
        val seen = c.observe { o -> c.forAccount("12345").boards.list(requestOptions = o) }.toList()
        assertEquals(listOf(ObservedSource.Network), seen.map { it.source })
        assertEquals(listOf(CachePolicy.CacheOnly, CachePolicy.NetworkOnly), ex.requests.map { it.requestOptions[CachePolicy.Key] })
    }

    @Test
    fun anErrorOnPageTwoOfTheCachePassKeepsTheCachedPrefix() = runTest {
        val ex = Recording { r, _ ->
            when {
                r.url == page2 && r.cacheOnly -> TODO("no cache past page 1")
                r.url == page2 -> status(200, "[$board,$board]")
                else -> firstPage(page2)
            }
        }
        val seen = client(ex).observeBoardPages().toList()
        assertEquals(listOf(ObservedSource.Cache, ObservedSource.Network), seen.map { it.source })
        assertEquals(1, seen[0].pages.size)
        assertFalse(seen[0].complete)
        assertEquals(listOf(1, 2), seen[1].pages.map { it.items.size })
    }

    // -- No page read after the collector is cancelled --

    /**
     * Cancels the collector while the first page read of [policy]'s pass is
     * suspended; that read catches the cancellation and returns a page with a
     * next link anyway. Returns how many page reads that pass made.
     */
    private suspend fun kotlinx.coroutines.test.TestScope.pageReadsAfterCancellingDuring(policy: CachePolicy): Int {
        val started = CompletableDeferred<Unit>()
        var reads = 0
        // An executor makes the cache pass run; the reads below never reach it.
        val c = client(Recording { _, _ -> error("unused") })
        val job = launch {
            c.observePages { continuation, o ->
                if (o[CachePolicy.Key] != policy) throw ExecutorException.CacheMiss()
                reads++
                if (continuation == null) {
                    started.complete(Unit)
                    try {
                        awaitCancellation()
                    } catch (_: CancellationException) {
                        // A fallback page despite the cancellation.
                    }
                }
                Page(listOf(1), page2, null)
            }.collect { }
        }
        started.await()
        job.cancelAndJoin()
        assertTrue(job.isCancelled)
        return reads
    }

    @Test
    fun noCachePageIsReadAfterTheCollectorIsCancelled() = runTest {
        assertEquals(1, pageReadsAfterCancellingDuring(CachePolicy.CacheOnly))
    }

    @Test
    fun noNetworkPageIsReadAfterTheCollectorIsCancelled() = runTest {
        assertEquals(1, pageReadsAfterCancellingDuring(CachePolicy.NetworkOnly))
    }
}
