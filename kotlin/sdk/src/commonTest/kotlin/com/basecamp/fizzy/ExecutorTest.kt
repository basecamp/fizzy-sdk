package com.basecamp.fizzy

import com.basecamp.fizzy.auth.MagicLinkFlow
import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.services.CreateBoardBody
import com.basecamp.fizzy.http.MaterializerEngine
import com.basecamp.fizzy.services.BaseService
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.respondOk
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import io.ktor.util.AttributeKey
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

/**
 * The app-executor path (basecamp-sdk SPEC.md §13 "Request Executor"), ported
 * from basecamp-sdk's Kotlin ExecutorTest and ExecutorErrorsPassThroughTest
 * onto Fizzy operations.
 */
class ExecutorTest {

    private val base = "https://fizzy.do"

    private val board = """{"id":"1","name":"B","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://x/1"}"""

    private val json = headersOf(HttpHeaders.ContentType, "application/json")

    /** A scripted executor: records every request and answers from [answer]. */
    private class Recording(val answer: suspend (ExecutorRequest, Int) -> ExecutorResponse) : RequestExecutor {
        val requests = mutableListOf<ExecutorRequest>()
        override suspend fun execute(request: ExecutorRequest): ExecutorResponse {
            requests.add(request)
            return answer(request, requests.size)
        }
    }

    private class Spy : FizzyHooks {
        val starts = mutableListOf<RequestInfo>()
        val ends = mutableListOf<RequestResult>()
        val retries = mutableListOf<Int>()
        val operationEnds = mutableListOf<OperationResult>()
        override fun onRequestStart(info: RequestInfo) { starts += info }
        override fun onRequestEnd(info: RequestInfo, result: RequestResult) { ends += result }
        override fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) { retries += attempt }
        override fun onOperationEnd(info: OperationInfo, result: OperationResult) { operationEnds += result }
    }

    private fun client(executor: RequestExecutor, block: FizzyClientBuilder.() -> Unit = {}): FizzyClient = FizzyClient {
        baseUrl = base
        this.executor = executor
        block()
    }

    private fun status(code: Int, body: String = "", url: String? = null, link: String? = null) = ExecutorResponse(
        code,
        if (link == null) json else headersOf(HttpHeaders.ContentType to listOf("application/json"), HttpHeaders.Link to listOf(link)),
        body.encodeToByteArray(),
        url,
    )

    // -- What the executor is handed --

    @Test
    fun buildsTheRequestWithoutAuthAndNeedsNoToken() = runTest {
        val ex = Recording { _, _ -> status(200, "[$board]") }
        val boards = client(ex).forAccount("12345").boards.list()

        assertEquals(1, boards.size)
        val r = ex.requests.single()
        assertEquals(HttpMethod.Get, r.method)
        assertEquals("$base/12345/boards.json", r.url)
        assertEquals("ListBoards", r.operation.operation)
        assertTrue(r.idempotent)
        assertNull(r.body)
        assertEquals(setOf("user-agent", "accept"), r.headers.names().map { it.lowercase() }.toSet())
    }

    @Test
    fun aCookieAuthStrategyBesideAnExecutorIsNeverCalled() = runTest {
        var called = 0
        val ex = Recording { _, _ -> status(200, "[$board]") }
        client(ex) { auth { called++ } }.forAccount("12345").boards.list()
        assertEquals(0, called)
        assertNull(ex.requests.single().headers[HttpHeaders.Cookie])
        assertNull(ex.requests.single().headers[HttpHeaders.Authorization])
    }

    @Test
    fun callerHeadersAndOptionsReachTheExecutor() = runTest {
        val key = AttributeKey<String>("AppTag")
        val ex = Recording { _, _ -> status(200, "[$board]") }
        val options = RequestOptions.Default.withHeader("X-Request-Tag", "t1").with(key, "v")
        client(ex).forAccount("12345").boards.list(requestOptions = options)

        val r = ex.requests.single()
        assertEquals("t1", r.headers["X-Request-Tag"])
        assertEquals("v", r.requestOptions[key])
        assertSame(options, r.requestOptions)
    }

    @Test
    fun aRefusedHeaderIsRefusedBeforeExecute() = runTest {
        val ex = Recording { _, _ -> status(200, "[$board]") }
        assertFailsWith<FizzyException.Usage> {
            client(ex).forAccount("12345").boards.list(requestOptions = RequestOptions(headers = mapOf("Cookie" to "x=1")))
        }
        assertEquals(0, ex.requests.size)
    }

    // -- One execute per call: no retry, no auth --

    @Test
    fun a503GetExecutesOnce() = runTest {
        val ex = Recording { _, _ -> status(503) }
        val e = assertFailsWith<FizzyException> { client(ex).forAccount("12345").boards.list() }
        assertEquals(503, e.httpStatus)
        assertEquals(1, ex.requests.size)
    }

    @Test
    fun a401WithATokenProviderExecutesOnceAndNeverAsksForAToken() = runTest {
        var tokenCalls = 0
        val ex = Recording { _, _ -> status(401) }
        val c = client(ex) { accessToken { tokenCalls++; "t" } }
        assertFailsWith<FizzyException.Auth> { c.forAccount("12345").boards.list() }
        assertEquals(1, ex.requests.size)
        assertEquals(0, tokenCalls)
        assertNull(ex.requests.single().headers[HttpHeaders.Authorization])
    }

    @Test
    fun aDeleteExecutesOnce() = runTest {
        val ex = Recording { _, _ -> status(503) }
        assertFailsWith<FizzyException> { client(ex).forAccount("12345").boards.delete("1") }
        assertEquals(1, ex.requests.size)
        assertTrue(ex.requests.single().idempotent)
    }

    @Test
    fun aPostIsMarkedNotIdempotentAndCarriesItsJsonBody() = runTest {
        val ex = Recording { _, _ -> status(201, board) }
        client(ex).forAccount("12345").boards.create(CreateBoardBody(name = "B"))

        val r = ex.requests.single()
        assertEquals(HttpMethod.Post, r.method)
        assertFalse(r.idempotent)
        assertEquals(1, r.retryPolicy.maxAttempts)
        assertEquals("application/json", r.headers[HttpHeaders.ContentType])
        val body = assertIs<RequestBody.Source.Bytes>(r.body?.source)
        assertTrue(body.bytes.decodeToString().contains("\"name\":\"B\""))
    }

    @Test
    fun theOperationsRetryPolicyReachesTheExecutor() = runTest {
        val ex = Recording { _, _ -> status(200, "[$board]") }
        client(ex).forAccount("12345").boards.list()
        val policy = ex.requests.single().retryPolicy
        assertEquals(3, policy.maxAttempts)
        assertEquals(setOf(429, 500, 503), policy.retryOn)
        assertEquals(1000, policy.baseDelayMs)
        assertEquals(RetryPolicy.Backoff.Exponential, policy.backoff)
    }

    @Test
    fun hooksFireOncePerExecuteWithAttemptOneAndNeverRetry() = runTest {
        val spy = Spy()
        val ex = Recording { _, _ -> status(503) }
        assertFailsWith<FizzyException> { client(ex) { hooks = spy }.forAccount("12345").boards.list() }
        assertEquals(listOf(1), spy.starts.map { it.attempt })
        assertEquals(listOf(503), spy.ends.map { it.statusCode })
        assertEquals(emptyList(), spy.retries)
    }

    @Test
    fun anAppExecutorClientBuildsNoNetworkEngine() = runTest {
        val ex = Recording { _, _ -> status(200, "[$board]") }
        val c = client(ex)
        c.forAccount("12345").boards.list()
        assertTrue(c.httpClient.httpClient.engine is MaterializerEngine)
    }

    // -- Walks: one execute per page, options on every page --

    @Test
    fun aListWalkExecutesOncePerPageWithTheOptionsOnEach() = runTest {
        val key = AttributeKey<String>("AppTag")
        val ex = Recording { _, n ->
            if (n == 1) status(200, "[$board]", link = "<$base/12345/boards.json?page=2>; rel=\"next\"") else status(200, "[$board]")
        }
        val options = RequestOptions.Default.withHeader("X-Request-Tag", "t").with(key, "v")
        val boards = client(ex).forAccount("12345").boards.list(requestOptions = options)

        assertEquals(2, boards.size)
        assertEquals(listOf("$base/12345/boards.json", "$base/12345/boards.json?page=2"), ex.requests.map { it.url })
        assertTrue(ex.requests.all { it.headers["X-Request-Tag"] == "t" && it.requestOptions[key] == "v" })
        assertTrue(ex.requests.all { it.operation.operation == "ListBoards" })
    }

    @Test
    fun everyPageOfAWalkAndAContinuationPageNameTheFirstPagesOperation() = runTest {
        val ex = Recording { _, n ->
            when (n) {
                1 -> status(200, "[$board]", link = "<$base/12345/boards.json?page=2>; rel=\"next\"")
                2 -> status(200, "[$board]", link = "<$base/12345/boards.json?page=3>; rel=\"next\"")
                3 -> status(200, "[$board]")
                4 -> status(200, "[$board]", link = "<$base/12345/boards.json?page=2>; rel=\"next\"")
                else -> status(200, "[$board]")
            }
        }
        val account = client(ex).forAccount("12345")

        assertEquals(3, account.boards.list().size)
        val first = account.boards.listPage()
        account.boards.listPage(first.next)

        assertEquals(
            listOf(
                "$base/12345/boards.json", "$base/12345/boards.json?page=2", "$base/12345/boards.json?page=3",
                "$base/12345/boards.json", "$base/12345/boards.json?page=2",
            ),
            ex.requests.map { it.url },
        )
        val op = ex.requests[0].operation
        assertEquals("Boards", op.service)
        assertEquals("ListBoards", op.operation)
        assertEquals(listOf(op, op, op), ex.requests.take(3).map { it.operation }, "walk pages 2 and 3")
        assertEquals(op, ex.requests[3].operation, "page read, first page")
        assertEquals(op, ex.requests[4].operation, "page read, continuation")
    }

    // -- Refusals --

    @Test
    fun configureIsRefusedBeforeExecute() = runTest {
        val ex = Recording { _, _ -> status(200, "[$board]") }
        val e = assertFailsWith<FizzyException.Usage> {
            client(ex).forAccount("12345").boards.list(requestOptions = RequestOptions(configure = {}))
        }
        assertTrue("configure" in e.message!!, e.message)
        assertEquals(0, ex.requests.size)
    }

    @Test
    fun anExecutorWithAnHttpClientIsRefused() {
        val http = HttpClient(MockEngine { respondOk() })
        val e = assertFailsWith<FizzyException.Usage> { client(Recording { _, _ -> status(200) }) { httpClient = http } }
        assertTrue("httpClient" in e.message!!, e.message)
        http.close()
    }

    @Test
    fun anExecutorWithAnEngineIsRefused() {
        val e = assertFailsWith<FizzyException.Usage> { client(Recording { _, _ -> status(200) }) { engine = MockEngine { respondOk() } } }
        assertTrue("engine" in e.message!!, e.message)
    }

    @Test
    fun anExecutorWithTheCacheIsRefused() {
        val e = assertFailsWith<FizzyException.Usage> { client(Recording { _, _ -> status(200) }) { enableCache = true } }
        assertTrue("enableCache" in e.message!!, e.message)
    }

    @Test
    fun aDefaultExecutorRefusesAnExecutorInside() {
        assertFailsWith<FizzyException.Usage> {
            DefaultExecutor { accessToken("t"); executor = RequestExecutor { status(200) } }
        }
    }

    @Test
    fun anExecutorStatusOutside200To599IsAUsageErrorNamingIt() = runTest {
        for (code in listOf(100, 101, 199, 600, 0, -1)) {
            val spy = Spy()
            val e = assertFailsWith<FizzyException.Usage>("$code") {
                client(Recording { _, _ -> status(code) }) { hooks = spy }.forAccount("12345").boards.list()
            }
            assertTrue("$code" in e.message!!, e.message)
            assertSame(e, spy.ends.single().error)
        }
    }

    @Test
    fun aFinalUrlThatIsNotAbsoluteIsUsageAndTheHookSeesIt() = runTest {
        val spy = Spy()
        val e = assertFailsWith<FizzyException.Usage> {
            client(Recording { _, _ -> status(200, "[$board]", url = "/12345/boards.json") }) { hooks = spy }
                .forAccount("12345").boards.list()
        }
        assertTrue("final URL" in e.message!!, e.message)
        assertSame(e, spy.ends.single().error)
    }

    @Test
    fun anEmptyFinalUrlIsNoneAndALinkResolvesAgainstTheRequest() = runTest {
        val ex = Recording { _, n -> status(200, "[$board]", url = "", link = if (n == 1) "<?page=2>; rel=\"next\"" else null) }
        val boards = client(ex).forAccount("12345").boards.list()
        assertEquals(2, boards.size)
        assertEquals("$base/12345/boards.json?page=2", ex.requests[1].url)
    }

    // -- Typed outcomes --

    @Test
    fun anExecutorCacheMissIsCacheMiss() = runTest {
        val miss = ExecutorException.CacheMiss("not in the store")
        val e = assertFailsWith<FizzyException.CacheMiss> {
            client(Recording { _, _ -> throw miss }).forAccount("12345").boards.list()
        }
        assertEquals(FizzyException.CODE_CACHE_MISS, e.code)
        assertFalse(e.retryable)
        assertNull(e.httpStatus)
        assertSame(miss, e.cause)
        assertEquals(11, e.exitCode)
    }

    @Test
    fun a504AnsweringOnlyIfCachedIsCacheMiss() = runTest {
        val ex = Recording { _, _ -> status(504) }
        val e = assertFailsWith<FizzyException.CacheMiss> {
            client(ex).forAccount("12345").boards.list(
                requestOptions = RequestOptions.Default.withHeader("Cache-Control", "max-age=0, only-if-cached"),
            )
        }
        assertEquals(504, e.httpStatus)
        assertFalse(e.retryable)
        assertEquals(1, ex.requests.size)
    }

    @Test
    fun a504WithoutOnlyIfCachedIsNotCacheMiss() = runTest {
        val e = assertFailsWith<FizzyException.Api> {
            client(Recording { _, _ -> status(504) }).forAccount("12345").boards.list(
                requestOptions = RequestOptions.Default.withHeader("Cache-Control", "no-cache"),
            )
        }
        assertEquals(504, e.httpStatus)
        assertTrue(e.retryable)
    }

    @Test
    fun anExecutorTimeoutIsARetryableNetworkError() = runTest {
        val timeout = ExecutorException.Timeout()
        val e = assertFailsWith<FizzyException.Network> {
            client(Recording { _, _ -> throw timeout }).forAccount("12345").boards.list()
        }
        assertTrue(e.retryable)
        assertSame(timeout, e.cause)
    }

    @Test
    fun aWithTimeoutInsideTheExecutorIsANetworkErrorNotCancellation() = runTest {
        val ex = Recording { _, _ -> withTimeout(10) { delay(1_000) }; status(200) }
        val e = assertFailsWith<FizzyException.Network> { client(ex).forAccount("12345").boards.list() }
        assertTrue(e.retryable)
    }

    @Test
    fun cancellationPropagatesUnwrapped() = runTest {
        val ex = Recording { _, _ -> throw CancellationException("caller went away") }
        val e = assertFailsWith<CancellationException> { client(ex).forAccount("12345").boards.list() }
        assertEquals("caller went away", e.message)
    }

    @Test
    fun uploadProgressIsDeclaredNotAssumed() {
        assertFalse(RequestExecutor { status(200) }.supportsUploadProgress)
        DefaultExecutor { accessToken("t") }.use { assertTrue(it.supportsUploadProgress) }
    }

    // -- The app's own errors pass through (basecamp-sdk #1172) --

    private class AppError(message: String) : Exception(message)

    @Test
    fun aServiceCallSurfacesTheExecutorsOwnInstanceAndTheHooksSeeIt() = runTest {
        val thrown = AppError("the app's own failure")
        val spy = Spy()
        val caught = assertFailsWith<AppError> {
            client(Recording { _, _ -> throw thrown }) { hooks = spy }.forAccount("12345").boards.list()
        }
        assertSame(thrown, caught)
        assertSame(thrown, spy.ends.single().error)
        assertSame(thrown, spy.operationEnds.single().error)
    }

    @Test
    fun anErrorTheExecutorThrowsEndsTheRequestHookAndReachesTheCallerAsItself() = runTest {
        // An Error, not an Exception: a selectively implemented executor's TODO().
        val thrown = NotImplementedError("execute is not implemented for this request")
        val spy = Spy()
        val ex = Recording { _, _ -> throw thrown }
        val caught = assertFailsWith<NotImplementedError> {
            client(ex) { hooks = spy }.forAccount("12345").boards.list()
        }
        assertSame(thrown, caught)
        assertEquals(1, ex.requests.size)
        assertEquals(1, spy.starts.size)
        assertSame(thrown, spy.ends.single().error, "the request hook ends once, carrying the executor's own Error")
    }

    /** Reaches the streaming walk, which no generated method calls. */
    private class FlowProbe(client: AccountClient) : BaseService(client) {
        fun boards(): Flow<String> = requestPaginatedAsFlow(
            OperationInfo("Boards", "ListBoards", "board", false, null, null),
            { httpGet("/boards.json", operationName = "ListBoards") },
        ) { listOf(it) }
    }

    @Test
    fun anErrorTheExecutorThrowsEndsTheOperationHookOnEveryReadPath() = runTest {
        val reads: List<Pair<String, suspend (AccountClient) -> Unit>> = listOf(
            "a single request" to { it.boards.get("1") },
            "a walk" to { it.boards.list() },
            "a page read" to { it.boards.listPage() },
            "the streaming walk" to { FlowProbe(it).boards().toList() },
        )
        for ((path, read) in reads) {
            val thrown = NotImplementedError("execute is not implemented for this request")
            val spy = Spy()
            val caught = assertFailsWith<NotImplementedError>(path) {
                read(client(Recording { _, _ -> throw thrown }) { hooks = spy }.forAccount("12345"))
            }
            assertSame(thrown, caught, path)
            assertSame(thrown, spy.ends.single().error, path)
            assertSame(thrown, spy.operationEnds.single().error, "$path: the operation hook ends once, carrying it")
        }
    }

    @Test
    fun aCallWithRequestOptionsSurfacesTheSameInstance() = runTest {
        val thrown = AppError("the app's own failure")
        val caught = assertFailsWith<AppError> {
            client(Recording { _, _ -> throw thrown }).forAccount("12345").boards.get(
                "1",
                RequestOptions.Default.withHeader("X-Request-Tag", "t"),
            )
        }
        assertSame(thrown, caught)
    }

    @Test
    fun aWalksSecondPageSurfacesTheSameInstance() = runTest {
        val thrown = AppError("page two failed")
        val ex = Recording { _, n ->
            if (n == 1) status(200, "[$board]", link = "<$base/12345/boards.json?page=2>; rel=\"next\"") else throw thrown
        }
        val caught = assertFailsWith<AppError> { client(ex).forAccount("12345").boards.list() }
        assertSame(thrown, caught)
        assertEquals(2, ex.requests.size)
    }

    @Test
    fun aFizzyExceptionTheExecutorThrowsPassesAsItself() = runTest {
        val thrown = FizzyException.Validation("refused by the app's stack")
        val caught = assertFailsWith<FizzyException.Validation> {
            client(Recording { _, _ -> throw thrown }).forAccount("12345").boards.list()
        }
        assertSame(thrown, caught)
    }

    // -- MagicLinkFlow goes through the executor like any operation --

    @Test
    fun aMagicLinkFlowSendsEachCallThroughTheExecutorWithItsOwnCookie() = runTest {
        val key = AttributeKey<String>("AppTag")
        val ex = Recording { r, _ ->
            when {
                r.url.endsWith("/session.json") -> status(201, """{"pending_authentication_token":"pend/1+2="}""")
                r.url.endsWith("/session/magic_link.json") -> status(200, """{"session_token":"st-1","requires_signup_completion":true}""")
                else -> status(201)
            }
        }
        val options = RequestOptions.Default.with(key, "flow")
        val flow = MagicLinkFlow(baseUrl = base, executor = ex)
        flow.requestMagicLink("user@example.com", options)
        val session = flow.redeemMagicLink("123456", options)
        flow.completeSignup(session.sessionToken, "Ada Lovelace", options)

        assertEquals(listOf("CreateSession", "RedeemMagicLink", "CompleteSignup"), ex.requests.map { it.operation.operation })
        assertNull(ex.requests[0].headers[HttpHeaders.Cookie])
        assertEquals("pending_authentication_token=pend%2F1%2B2%3D", ex.requests[1].headers[HttpHeaders.Cookie])
        assertEquals("session_token=st-1", ex.requests[2].headers[HttpHeaders.Cookie])
        assertTrue(ex.requests.all { it.headers[HttpHeaders.Authorization] == null })
        assertTrue(ex.requests.all { it.skipAuth }, "every flow request skips the client's auth")
        assertTrue(ex.requests.all { it.requestOptions[key] == "flow" })
        flow.close()
    }

    @Test
    fun aMagicLinkFlowSignsUpThroughTheExecutorWithThePercentEncodedSession() = runTest {
        val ex = Recording { _, _ -> status(201) }
        val flow = MagicLinkFlow(baseUrl = base, executor = ex)
        flow.completeSignup("ab;c=d e", "Ada Lovelace")
        assertEquals("session_token=ab%3Bc%3Dd%20e", ex.requests.single().headers[HttpHeaders.Cookie])
        flow.close()
    }

    @Test
    fun aMagicLinkFlowRefusesAnEngineBesideAnExecutor() {
        assertFailsWith<FizzyException.Usage> {
            MagicLinkFlow(baseUrl = base, engine = MockEngine { respondOk() }, executor = Recording { _, _ -> status(200) })
        }
    }

    // -- A returned 304 is no success --

    @Test
    fun aReturned304StaysAnApiError() = runTest {
        for (code in listOf(304, 500)) {
            val e = assertFailsWith<FizzyException>("$code") {
                client(Recording { _, _ -> status(code) }).forAccount("12345").boards.list()
            }
            assertEquals(FizzyException.CODE_API, e.code, "$code")
            assertEquals(code, e.httpStatus, "$code")
        }
    }

    // -- Next links are checked against the API origin --

    @Test
    fun aNextLinkOnTheOriginTheExecutorRedirectedToIsRefused() = runTest {
        val ex = Recording { _, _ ->
            status(200, "[$board]", url = "https://elsewhere.example/12345/boards.json", link = "<?page=2>; rel=\"next\"")
        }
        val e = assertFailsWith<FizzyException.Validation> { client(ex).forAccount("12345").boards.list() }
        assertTrue("elsewhere.example" in e.message!!, e.message)
        assertEquals(1, ex.requests.size, "the next link on the redirected origin is never followed")
    }

    @Test
    fun aForeignNextLinkIsRefusedWithTheDefaultStacksError() = runTest {
        for (link in listOf(
            "//evil.example/12345/boards.json?page=2",
            "HTTPS://evil.example/12345/boards.json?page=2",
            "http://fizzy.do/12345/boards.json?page=2",
            "https://fizzy.do:8443/12345/boards.json?page=2",
        )) {
            val ex = Recording { _, _ -> status(200, "[$board]", link = "<$link>; rel=\"next\"") }
            val thrown = assertFailsWith<FizzyException.Validation>(link) { client(ex).forAccount("12345").boards.list() }
            assertEquals(1, ex.requests.size, "$link was never sent")

            var stackSends = 0
            val stack = FizzyClient {
                accessToken("t")
                baseUrl = base
                engine = MockEngine {
                    stackSends++
                    respond("[$board]", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType to listOf("application/json"), HttpHeaders.Link to listOf("<$link>; rel=\"next\"")))
                }
            }
            val stackThrown = assertFailsWith<FizzyException.Validation>(link) { stack.forAccount("12345").boards.list() }
            assertEquals(1, stackSends, "$link was never sent by the default stack")
            assertEquals(stackThrown.message, thrown.message, link)
            stack.close()
        }
    }

    // -- Walks resolve against the final URL and check the API origin --
    // (ported from basecamp-sdk's ExecutorTest; fizzy has no localhost carve-out)

    /** An executor answering request n with finals[n] as its final URL and links[n] as its next link. */
    private fun pages(finals: List<String>, links: List<String>) = Recording { r, n ->
        status(200, "[$board]", url = finals.getOrNull(n - 1) ?: r.url, link = links.getOrNull(n - 1)?.let { "<$it>; rel=\"next\"" })
    }

    /** What the default stack throws for a first page whose next link is [target]. */
    private suspend fun defaultStackRefusal(target: String): Throwable? {
        val stack = FizzyClient {
            accessToken("t")
            baseUrl = base
            engine = MockEngine {
                respond("[$board]", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType to listOf("application/json"), HttpHeaders.Link to listOf("<$target>; rel=\"next\"")))
            }
        }
        return try {
            stack.forAccount("12345").boards.list(); null
        } catch (e: FizzyException) {
            e
        } finally {
            stack.close()
        }
    }

    @Test
    fun walksResolveAgainstTheFinalUrlAndCheckTheApiOrigin() = runTest {
        // A relative link resolves against each page's final URL.
        run {
            val ex = pages(
                listOf("$base/12345/moved/first.json", "$base/12345/elsewhere/second.json"),
                listOf("next.json?page=2", "after.json?page=3"),
            )
            client(ex).forAccount("12345").boards.list()
            assertEquals(3, ex.requests.size)
            assertEquals("$base/12345/moved/next.json?page=2", ex.requests[1].url)
            assertEquals("$base/12345/elsewhere/after.json?page=3", ex.requests[2].url)
        }
        // An absolute link back to the API origin from a foreign final URL is followed.
        run {
            val ex = pages(listOf("https://mirror.example.com/12345/first.json"), listOf("$base/12345/boards.json?page=2"))
            client(ex).forAccount("12345").boards.list()
            assertEquals(2, ex.requests.size)
            assertEquals("$base/12345/boards.json?page=2", ex.requests[1].url)
        }
        // A link on the final URL's foreign origin is refused as the default stack refuses it.
        for (link in listOf("next.json?page=2", "https://mirror.example.com/12345/next.json?page=2")) {
            val ex = pages(listOf("https://mirror.example.com/12345/first.json"), listOf(link))
            val thrown = assertFailsWith<FizzyException.Validation>(link) { client(ex).forAccount("12345").boards.list() }
            val want = defaultStackRefusal("https://mirror.example.com/12345/next.json?page=2")
            assertTrue(want is FizzyException.Validation, "default stack gave $want")
            assertEquals(want.message, thrown.message, link)
            assertEquals(1, ex.requests.size, "$link was never sent")
        }
    }

    @Test
    fun aRelativeNextLinkResolvesAgainstTheExecutorsUrlByRfc3986() = runTest {
        val page = "$base/12345/boards/9/cards.json"
        for ((link, expected) in listOf(
            "cards.json?page=2" to "$page?page=2",
            "?page=2" to "$page?page=2",
            "/12345/boards/9/cards.json?page=2" to "$page?page=2",
            "../8/cards.json?page=2" to "$base/12345/boards/8/cards.json?page=2",
        )) {
            val ex = pages(listOf(page), listOf(link))
            client(ex).forAccount("12345").boards.list()
            assertEquals(2, ex.requests.size, link)
            assertEquals(expected, ex.requests[1].url, link)
        }
    }

    // -- A binary body goes through the executor once --

    @Test
    fun aBinaryUploadIsHandedToTheExecutorOnceWithItsContentType() = runTest {
        val ex = Recording { _, _ -> status(503) }
        val c = client(ex)
        // The binary path hands back the response; its caller maps the status.
        val response = c.httpClient.requestBinaryWithRetry(HttpMethod.Post, "$base/12345/uploads", byteArrayOf(1, 2, 3), "image/png")
        assertEquals(503, response.status.value)
        val r = ex.requests.single()
        assertEquals(HttpMethod.Post, r.method)
        assertFalse(r.idempotent)
        assertEquals("image/png", r.body?.contentType)
        assertEquals(listOf<Byte>(1, 2, 3), assertIs<RequestBody.Source.Bytes>(r.body?.source).bytes.toList())
    }

    // -- A wrapped DefaultExecutor's own errors pass on as the SDK made them --

    @Test
    fun aWrappedDefaultExecutorStillSurfacesTheSdksNetworkErrorForATransportFailure() = runTest {
        val inner = DefaultExecutor {
            accessToken("t")
            baseUrl = base
            enableRetry = false
            engine = MockEngine { throw RuntimeException("connection reset") }
        }
        var seen: Throwable? = null
        val wrapper = RequestExecutor { r ->
            try {
                inner.execute(r)
            } catch (e: Exception) {
                seen = e
                throw e
            }
        }
        val thrown = assertFailsWith<FizzyException.Network> { client(wrapper).forAccount("12345").boards.list() }
        assertSame(seen, thrown, "the wrapper's verdict passes as itself")
        assertIs<RuntimeException>(thrown.cause)
        assertTrue(thrown.retryable)
        inner.close()
    }

    @Test
    fun aWrappedDefaultExecutorsAuthFailureMatchesTheSdksOwnPath() = runTest {
        val thrown = IllegalStateException("keychain locked")
        val failing = AuthStrategy { throw thrown }
        val sdkStack = DefaultExecutor { auth(failing); baseUrl = base; engine = MockEngine { respondOk() } }
        val wrapped = runCatching { client(RequestExecutor { sdkStack.execute(it) }).forAccount("12345").boards.get("1") }.exceptionOrNull()
        val executorless = FizzyClient { auth(failing); baseUrl = base; engine = MockEngine { respondOk() } }
        val direct = runCatching { executorless.forAccount("12345").boards.get("1") }.exceptionOrNull()
        assertEquals(direct?.let { it::class }, wrapped?.let { it::class })
        assertEquals(direct?.message, wrapped?.message)
        executorless.close()
        sdkStack.close()
    }
}
