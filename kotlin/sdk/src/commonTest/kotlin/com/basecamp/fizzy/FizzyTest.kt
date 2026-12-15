package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.columns
import com.basecamp.fizzy.generated.identity
import com.basecamp.fizzy.generated.pins
import com.basecamp.fizzy.generated.services.CreateBoardBody
import com.basecamp.fizzy.generated.services.UpdateMyTimezoneBody
import com.basecamp.fizzy.http.FizzyHttpClient
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlin.test.assertFalse
import kotlin.test.assertFailsWith
import kotlin.time.Duration

class FizzyTest {

    // -- FizzyException type defaults --

    @Test
    fun testAuthExceptionDefaults() {
        val e = FizzyException.Auth()
        assertEquals(FizzyException.CODE_AUTH, e.code)
        assertEquals(401, e.httpStatus)
        assertFalse(e.retryable)
        assertEquals(3, e.exitCode)
    }

    @Test
    fun testForbiddenExceptionDefaults() {
        val e = FizzyException.Forbidden()
        assertEquals(FizzyException.CODE_FORBIDDEN, e.code)
        assertEquals(403, e.httpStatus)
        assertFalse(e.retryable)
        assertEquals(4, e.exitCode)
    }

    @Test
    fun testNotFoundExceptionDefaults() {
        val e = FizzyException.NotFound()
        assertEquals(FizzyException.CODE_NOT_FOUND, e.code)
        assertEquals(404, e.httpStatus)
        assertFalse(e.retryable)
        assertEquals(2, e.exitCode)
    }

    @Test
    fun testRateLimitExceptionDefaults() {
        val e = FizzyException.RateLimit()
        assertEquals(FizzyException.CODE_RATE_LIMIT, e.code)
        assertEquals(429, e.httpStatus)
        assertTrue(e.retryable)
        assertEquals(5, e.exitCode)
    }

    @Test
    fun testNetworkExceptionDefaults() {
        val e = FizzyException.Network()
        assertEquals(FizzyException.CODE_NETWORK, e.code)
        assertEquals(null, e.httpStatus)
        assertTrue(e.retryable)
        assertEquals(6, e.exitCode)
    }

    @Test
    fun testApiExceptionDefaults() {
        val e = FizzyException.Api("Server error", 500)
        assertEquals(FizzyException.CODE_API, e.code)
        assertEquals(500, e.httpStatus)
        assertTrue(e.retryable)
        assertEquals(7, e.exitCode)
    }

    @Test
    fun testApiExceptionNon5xxNotRetryable() {
        val e = FizzyException.Api("Bad gateway", 502)
        assertTrue(e.retryable)
        val e2 = FizzyException.Api("Teapot", 418, retryable = false)
        assertFalse(e2.retryable)
    }

    @Test
    fun testValidationExceptionDefaults() {
        val e = FizzyException.Validation("Invalid input")
        assertEquals(FizzyException.CODE_VALIDATION, e.code)
        assertEquals(422, e.httpStatus)
        assertFalse(e.retryable)
        assertEquals(9, e.exitCode)
    }

    @Test
    fun testAmbiguousExceptionDefaults() {
        val e = FizzyException.Ambiguous("card", listOf("Card A", "Card B"))
        assertEquals(FizzyException.CODE_AMBIGUOUS, e.code)
        assertEquals(null, e.httpStatus)
        assertFalse(e.retryable)
        assertEquals(8, e.exitCode)
        assertEquals("card", e.resource)
        assertEquals(listOf("Card A", "Card B"), e.matches)
    }

    @Test
    fun testUsageExceptionDefaults() {
        val e = FizzyException.Usage("Bad argument")
        assertEquals(FizzyException.CODE_USAGE, e.code)
        assertEquals(null, e.httpStatus)
        assertFalse(e.retryable)
        assertEquals(1, e.exitCode)
    }

    // -- exitCodeFor mapping --

    @Test
    fun testExitCodeMapping() {
        assertEquals(1, FizzyException.exitCodeFor(FizzyException.CODE_USAGE))
        assertEquals(2, FizzyException.exitCodeFor(FizzyException.CODE_NOT_FOUND))
        assertEquals(3, FizzyException.exitCodeFor(FizzyException.CODE_AUTH))
        assertEquals(4, FizzyException.exitCodeFor(FizzyException.CODE_FORBIDDEN))
        assertEquals(5, FizzyException.exitCodeFor(FizzyException.CODE_RATE_LIMIT))
        assertEquals(6, FizzyException.exitCodeFor(FizzyException.CODE_NETWORK))
        assertEquals(7, FizzyException.exitCodeFor(FizzyException.CODE_API))
        assertEquals(8, FizzyException.exitCodeFor(FizzyException.CODE_AMBIGUOUS))
        assertEquals(9, FizzyException.exitCodeFor(FizzyException.CODE_VALIDATION))
    }

    @Test
    fun testExitCodeForUnknownDefaultsToApi() {
        assertEquals(7, FizzyException.exitCodeFor("unknown_code"))
    }

    // -- fromHttpStatus factory --

    @Test
    fun testFromHttpStatus401() {
        assertIs<FizzyException.Auth>(FizzyException.fromHttpStatus(401))
    }

    @Test
    fun testFromHttpStatus403() {
        assertIs<FizzyException.Forbidden>(FizzyException.fromHttpStatus(403))
    }

    @Test
    fun testFromHttpStatus404() {
        assertIs<FizzyException.NotFound>(FizzyException.fromHttpStatus(404))
    }

    @Test
    fun testFromHttpStatus429() {
        assertIs<FizzyException.RateLimit>(FizzyException.fromHttpStatus(429))
    }

    @Test
    fun testFromHttpStatus422() {
        val e = FizzyException.fromHttpStatus(422)
        assertIs<FizzyException.Validation>(e)
        assertEquals("Validation failed", e.message)
    }

    /** The body-to-message table every SDK's unit tests share. */
    @Test
    fun testValidationMessageTable() {
        val cases = listOf(
            "{\"title\":[\"can't be blank\",\"is too short\"],\"avatar\":[\"must be a JPEG, PNG, GIF, or WebP image\"]}" to "avatar: must be a JPEG, PNG, GIF, or WebP image; title: can't be blank, is too short",
            "{\"error\":\"Name can't be blank\"}" to "Name can't be blank",
            "{\"message\":\"Name can't be blank\",\"name\":[\"blank\"]}" to "Name can't be blank",
            "{\"error\":\"first\",\"message\":\"second\"}" to "first",
            "{\"message\":[\"can't be blank\"]}" to "message: can't be blank",
            "{\"error\":\"\",\"name\":\"is taken\"}" to "name: is taken",
            "{\"error\":3,\"title\":[\"a\",3],\"name\":[\"b\",null,\"\"]}" to "name: b",
            "" to "Validation failed",
            "not json" to "Validation failed",
            "{}" to "Validation failed",
            "{\"base\":[]}" to "Validation failed",
            "{\"count\":3}" to "Validation failed",
            "[]" to "Validation failed",
            "null" to "Validation failed",
        )
        for ((body, want) in cases) {
            assertEquals(want, FizzyException.validationMessage(body), "body $body")
        }
    }

    @Test
    fun test422KeepsFieldErrorsAndBody() = runTest {
        val body = """{"title":["can't be blank"],"avatar":["is invalid"]}"""
        val engine = MockEngine {
            respond(body, HttpStatusCode.UnprocessableEntity, headersOf(HttpHeaders.ContentType, "application/json"))
        }
        val client = FizzyClient(
            authStrategy = BearerAuth(StaticTokenProvider("test-token")),
            config = FizzyConfig(baseUrl = "https://fizzy.do", userAgent = "test/1.0", timeout = Duration.INFINITE),
            hooks = NoopHooks,
            engine = engine,
            externalHttpClient = null,
        )
        val e = assertFailsWith<FizzyException.Validation> {
            client.forAccount("999").boards.create(CreateBoardBody(name = ""))
        }
        assertEquals("avatar: is invalid; title: can't be blank", e.message)
        assertEquals(body, e.body)
        client.close()
    }

    @Test
    fun testFromHttpStatus400() {
        assertIs<FizzyException.Validation>(FizzyException.fromHttpStatus(400))
    }

    @Test
    fun testFromHttpStatus500() {
        assertIs<FizzyException.Api>(FizzyException.fromHttpStatus(500))
    }

    @Test
    fun testFromHttpStatus503() {
        val e = FizzyException.fromHttpStatus(503)
        assertIs<FizzyException.Api>(e)
        assertTrue(e.retryable)
    }

    @Test
    fun testFromHttpStatusRetryAfterPassedThrough() {
        val e = FizzyException.fromHttpStatus(429, retryAfterSeconds = 30)
        assertIs<FizzyException.RateLimit>(e)
        assertEquals(30, e.retryAfterSeconds)
    }

    @Test
    fun testFromHttpStatusRequestIdPassedThrough() {
        val e = FizzyException.fromHttpStatus(404, requestId = "req-123")
        assertIs<FizzyException.NotFound>(e)
        assertEquals("req-123", e.requestId)
    }

    // -- Error message truncation --

    @Test
    fun testShortMessageNotTruncated() {
        val msg = "Short error"
        assertEquals(msg, FizzyException.truncateMessage(msg))
    }

    @Test
    fun testLongMessageTruncated() {
        val msg = "x".repeat(600)
        val truncated = FizzyException.truncateMessage(msg)
        assertTrue(truncated.length <= 500)
        assertTrue(truncated.endsWith("..."))
    }

    @Test
    fun testExactLengthNotTruncated() {
        val msg = "x".repeat(500)
        assertEquals(msg, FizzyException.truncateMessage(msg))
    }

    // -- FizzyConfig defaults --

    @Test
    fun testConfigDefaults() {
        val config = FizzyConfig()
        assertEquals("https://app.fizzy.do", config.baseUrl)
        assertTrue(config.userAgent.contains("fizzy-sdk-kotlin"))
        assertFalse(config.enableCache)
        assertTrue(config.enableRetry)
    }

    @Test
    fun testConfigMaxPagesDefault() {
        val config = FizzyConfig()
        assertEquals(10_000, config.maxPages)
    }

    @Test
    fun testConfigMaxRetriesDefault() {
        val config = FizzyConfig()
        assertEquals(3, config.maxRetries)
    }

    // -- Pagination utilities --

    @Test
    fun testParseNextLinkValid() {
        val link = """<https://fizzy.do/999/boards.json?page=2>; rel="next""""
        assertEquals("https://fizzy.do/999/boards.json?page=2", parseNextLink(link))
    }

    @Test
    fun testParseNextLinkNull() {
        assertEquals(null, parseNextLink(null))
        assertEquals(null, parseNextLink(""))
        assertEquals(null, parseNextLink("   "))
    }

    @Test
    fun testParseNextLinkNoNext() {
        val link = """<https://fizzy.do/999/boards.json?page=1>; rel="prev""""
        assertEquals(null, parseNextLink(link))
    }

    @Test
    fun testIsSameOriginSame() {
        assertTrue(isSameOrigin("https://fizzy.do/boards", "https://fizzy.do/cards"))
    }

    @Test
    fun testIsSameOriginDifferent() {
        assertFalse(isSameOrigin("https://fizzy.do/boards", "https://evil.com/boards"))
    }

    @Test
    fun testIsSameOriginDifferentScheme() {
        assertFalse(isSameOrigin("https://fizzy.do/boards", "http://fizzy.do/boards"))
    }

    @Test
    fun testCrossOriginPaginationThrows() = runTest {
        // MockEngine returns a valid first page with a cross-origin Link header.
        // The real requestPaginated code in BaseService must reject it.
        val mockEngine = MockEngine { request ->
            respond(
                content = """[{"id":1,"name":"Board","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/boards/1"}]""",
                status = HttpStatusCode.OK,
                headers = headersOf(
                    HttpHeaders.ContentType to listOf("application/json"),
                    HttpHeaders.Link to listOf("""<https://evil.com/boards?page=2>; rel="next""""),
                ),
            )
        }

        val client = FizzyClient(
            authStrategy = BearerAuth(StaticTokenProvider("test-token")),
            config = FizzyConfig(baseUrl = "https://fizzy.do", userAgent = "test/1.0", timeout = Duration.INFINITE),
            hooks = NoopHooks,
            engine = mockEngine,
            externalHttpClient = null,
        )

        val account = client.forAccount("999")
        val ex = assertFailsWith<FizzyException.Validation> {
            account.boards.list()
        }
        assertTrue(ex.message!!.contains("Cross-origin"))
        assertTrue(ex.message!!.contains("evil.com"))
        client.close()
    }

    @Test
    fun testParseRetryAfterValid() {
        assertEquals(5, parseRetryAfter("5"))
    }

    @Test
    fun testParseRetryAfterNull() {
        assertEquals(null, parseRetryAfter(null))
        assertEquals(null, parseRetryAfter(""))
        assertEquals(null, parseRetryAfter("abc"))
    }

    @Test
    fun testParseRetryAfterZero() {
        assertEquals(null, parseRetryAfter("0"))
    }

    @Test
    fun testParseRetryAfterSaturatesAWideDelta() {
        assertEquals(Int.MAX_VALUE, parseRetryAfter("99999999999"))
        assertEquals(Int.MAX_VALUE, parseRetryAfter("1234567890123456789012345"))
        assertEquals(Int.MAX_VALUE, parseRetryAfter("2147483648"))
        assertEquals(2147483647, parseRetryAfter("2147483647"))
        assertEquals(7, parseRetryAfter("0007"))
        assertEquals(null, parseRetryAfter("0000"))
    }

    @Test
    fun testParseRetryAfterRejectsASign() {
        assertEquals(null, parseRetryAfter("+5"))
        assertEquals(null, parseRetryAfter("-5"))
        assertEquals(null, parseRetryAfter("5.0"))
    }

    @Test
    fun testParseRetryAfterReadsAnHttpDate() {
        assertEquals(Int.MAX_VALUE, parseRetryAfter("Fri, 31 Dec 9999 23:59:59 GMT"))
        assertEquals(null, parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT"))
        assertEquals(null, parseRetryAfter("Fri, 31 Dec 9999 25:99:99 XYZ"))
    }

    // -- A Retry-After past the ceiling is not waited out --

    private fun rateLimited(retryAfter: String, sent: MutableList<String>) = FizzyClient {
        accessToken("t")
        baseUrl = "https://fizzy.do"
        engine = MockEngine { request ->
            sent += request.url.toString()
            if (sent.size == 1) {
                respond("", HttpStatusCode.TooManyRequests, headersOf(HttpHeaders.RetryAfter, retryAfter))
            } else {
                respond("[]", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
            }
        }
    }

    @Test
    fun testARetryAfterPastTheCeilingIsNotWaitedOut() = runTest {
        val cases = mapOf(
            "86400" to 86400,
            "99999999999" to Int.MAX_VALUE,
            "1234567890123456789012345" to Int.MAX_VALUE,
            "Fri, 31 Dec 9999 23:59:59 GMT" to Int.MAX_VALUE,
        )
        for ((header, reported) in cases) {
            val sent = mutableListOf<String>()
            val start = testScheduler.currentTime
            val client = rateLimited(header, sent)
            val e = try {
                assertFailsWith<FizzyException.RateLimit> { client.forAccount("999").boards.list() }
            } finally {
                client.close()
            }
            assertEquals(1, sent.size, "Retry-After $header was resent")
            assertEquals(reported, e.retryAfterSeconds, "Retry-After $header")
            assertEquals(0L, testScheduler.currentTime - start, "Retry-After $header was waited on")
        }
    }

    @Test
    fun testARetryAfterAtTheCeilingIsWaitedOut() = runTest {
        for (seconds in listOf(1, 2, MAX_RETRY_AFTER_SECONDS)) {
            val sent = mutableListOf<String>()
            val start = testScheduler.currentTime
            val client = rateLimited("$seconds", sent)
            try {
                client.forAccount("999").boards.list()
            } finally {
                client.close()
            }
            assertEquals(2, sent.size)
            assertEquals(seconds * 1000L, testScheduler.currentTime - start)
        }
    }

    @Test
    fun testPinsListUsesAccountScopedPath() = runTest {
        val requestedUrls = mutableListOf<String>()
        val mockEngine = MockEngine { request ->
            requestedUrls += request.url.toString()
            respond(
                content = "[]",
                status = HttpStatusCode.OK,
                headers = headersOf(HttpHeaders.ContentType to listOf("application/json")),
            )
        }

        val client = FizzyClient(
            authStrategy = BearerAuth(StaticTokenProvider("test-token")),
            config = FizzyConfig(baseUrl = "https://fizzy.do", userAgent = "test/1.0", timeout = Duration.INFINITE),
            hooks = NoopHooks,
            engine = mockEngine,
            externalHttpClient = null,
        )

        client.forAccount("999").pins.list()
        assertEquals("https://fizzy.do/999/my/pins.json", requestedUrls.single())
        client.close()
    }

    @Test
    fun testUpdateTimezoneUsesAccountScopedPath() = runTest {
        val requestedUrls = mutableListOf<String>()
        val requestBodies = mutableListOf<String>()
        val mockEngine = MockEngine { request ->
            requestedUrls += request.url.toString()
            requestBodies += request.body.toByteArray().decodeToString()
            respond(
                content = "",
                status = HttpStatusCode.NoContent,
                headers = headersOf(HttpHeaders.ContentType to listOf("application/json")),
            )
        }

        val client = FizzyClient(
            authStrategy = BearerAuth(StaticTokenProvider("test-token")),
            config = FizzyConfig(baseUrl = "https://fizzy.do", userAgent = "test/1.0", timeout = Duration.INFINITE),
            hooks = NoopHooks,
            engine = mockEngine,
            externalHttpClient = null,
        )

        client.forAccount("999").identity.updateTimezone(UpdateMyTimezoneBody(timezoneName = "America/New_York"))
        assertEquals("https://fizzy.do/999/my/timezone.json", requestedUrls.single())
        assertTrue(requestBodies.single().contains("\"timezone_name\":\"America/New_York\""))
        client.close()
    }

    // Pins Column.color as a structured {name, value} object. The live API
    // returns color this way; an earlier schema typed it as a string and broke
    // typed Column decoding.
    @Test
    fun testColumnGetDecodesColorObject() = runTest {
        val mockEngine = MockEngine { _ ->
            respond(
                content = """{"id":"abc123","name":"In Progress","color":{"name":"Blue","value":"var(--color-card-1)"},"created_at":"2026-04-30T00:00:00Z","cards_url":"https://example.com/cards"}""",
                status = HttpStatusCode.OK,
                headers = headersOf(HttpHeaders.ContentType to listOf("application/json")),
            )
        }

        val client = FizzyClient(
            authStrategy = BearerAuth(StaticTokenProvider("test-token")),
            config = FizzyConfig(baseUrl = "https://fizzy.do", userAgent = "test/1.0", timeout = Duration.INFINITE),
            hooks = NoopHooks,
            engine = mockEngine,
            externalHttpClient = null,
        )

        val column = client.forAccount("999").columns.get("board1", "abc123")
        assertEquals("Blue", column.color?.name)
        assertEquals("var(--color-card-1)", column.color?.value)
        client.close()
    }

    // -- retry cap --

    @Test
    fun testComputeMaxAttemptsFloorsAtOneAndCeilsTheOperationBudget() {
        assertEquals(1, FizzyHttpClient.computeMaxAttempts(0, 3))
        assertEquals(1, FizzyHttpClient.computeMaxAttempts(0, null))
        assertEquals(2, FizzyHttpClient.computeMaxAttempts(2, 3))
        assertEquals(3, FizzyHttpClient.computeMaxAttempts(5, 3))
        assertEquals(5, FizzyHttpClient.computeMaxAttempts(5, null))
    }

    private fun alwaysUnavailableEngine(requests: MutableList<String>) = MockEngine { request ->
        requests += request.url.toString()
        respond(
            content = """{"error":"Service unavailable"}""",
            status = HttpStatusCode.ServiceUnavailable,
            headers = headersOf(HttpHeaders.ContentType to listOf("application/json")),
        )
    }

    @Test
    fun testZeroMaxRetriesSendsExactlyOneRequestOnAGovernedOperation() = runTest {
        // GetBoard carries a retry budget of 3 in the behavior model, and 503 is
        // in its retry set, so only the client cap stands between one attempt and
        // three here. A cap of 0 is "no retries", not "no request".
        val requests = mutableListOf<String>()
        val client = FizzyClient {
            accessToken("test-token")
            baseUrl = "https://fizzy.do"
            engine = alwaysUnavailableEngine(requests)
            maxRetries = 0
        }

        val ex = assertFailsWith<FizzyException.Api> {
            client.forAccount("999").boards.get("abc123")
        }
        assertEquals(503, ex.httpStatus)
        assertEquals(listOf("https://fizzy.do/999/boards/abc123"), requests)
        client.close()
    }

    @Test
    fun testMaxRetriesIsACeilingOnTheOperationBudget() = runTest {
        val requests = mutableListOf<String>()
        val client = FizzyClient {
            accessToken("test-token")
            baseUrl = "https://fizzy.do"
            engine = alwaysUnavailableEngine(requests)
            maxRetries = 2
        }

        assertFailsWith<FizzyException.Api> {
            client.forAccount("999").boards.get("abc123")
        }
        assertEquals(2, requests.size)
        client.close()
    }

    @Test
    fun testFollowUpPagesKeepTheOperationBudgetUnderARaisedCap() = runTest {
        // ListBoards has a modelled budget of 3. The first page carries the
        // operation name; the pages a Link header leads to must carry it too,
        // or a cap raised above the model would apply in full to page two.
        val requests = mutableListOf<String>()
        val mockEngine = MockEngine { request ->
            requests += request.url.toString()
            if (requests.size == 1) {
                respond(
                    content = """[{"id":1,"name":"Board","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/boards/1"}]""",
                    status = HttpStatusCode.OK,
                    headers = headersOf(
                        HttpHeaders.ContentType to listOf("application/json"),
                        HttpHeaders.Link to listOf("""<https://fizzy.do/999/boards.json?page=2>; rel="next""""),
                    ),
                )
            } else {
                respond(
                    content = """{"error":"Service unavailable"}""",
                    status = HttpStatusCode.ServiceUnavailable,
                    headers = headersOf(HttpHeaders.ContentType to listOf("application/json")),
                )
            }
        }
        val client = FizzyClient {
            accessToken("test-token")
            baseUrl = "https://fizzy.do"
            engine = mockEngine
            maxRetries = 5
        }

        assertFailsWith<FizzyException.Api> {
            client.forAccount("999").boards.list()
        }
        assertEquals(1 + 3, requests.size)
        client.close()
    }
}
