package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.cards
import com.basecamp.fizzy.generated.models.Board
import com.basecamp.fizzy.generated.services.ListCardsPageOptions
import com.basecamp.fizzy.services.BaseService
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.time.Duration

/**
 * Page siblings of link-paginated operations (README, "Single-page reads"):
 * one request per call, that page's items, and a continuation that round-trips
 * as a plain string. URLs are compared whole, never by substring.
 */
class PageReadTest {

    private val origin = "https://fizzy.do"

    private class Recorded(
        val urls: MutableList<String> = mutableListOf(),
        val operations: MutableList<String> = mutableListOf(),
    )

    private fun mockClient(recorded: Recorded, baseUrl: String = origin, handler: MockRequestHandler): FizzyClient {
        val engine = MockEngine { request ->
            recorded.urls += request.url.toString()
            handler(request)
        }
        return FizzyClient(
            authStrategy = BearerAuth(StaticTokenProvider("test-token")),
            config = FizzyConfig(baseUrl = baseUrl, userAgent = "test/1.0", timeout = Duration.INFINITE),
            hooks = object : FizzyHooks {
                override fun onOperationStart(info: OperationInfo) {
                    recorded.operations += info.operation
                }
            },
            engine = engine,
            externalHttpClient = null,
        )
    }

    private fun boardJson(id: Int) =
        """{"id":"b$id","name":"Board $id","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"$origin/999/boards/b$id"}"""

    private fun MockRequestHandleScope.json(body: String, vararg headers: Pair<String, String>) = respond(
        content = body,
        status = HttpStatusCode.OK,
        headers = headersOf(
            *(listOf(HttpHeaders.ContentType to ContentType.Application.Json.toString()) + headers)
                .map { it.first to listOf(it.second) }.toTypedArray()
        ),
    )

    @Test
    fun firstPageSendsOneRequestAndReturnsTheContinuation() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) {
            json("[${boardJson(1)},${boardJson(2)}]", "Link" to """</999/boards.json?page=2>; rel="next"""")
        }

        val page: Page<Board> = client.forAccount("999").boards.listPage()

        assertEquals(listOf("$origin/999/boards.json"), recorded.urls)
        assertEquals(listOf("ListBoards"), recorded.operations, "hooks name the walking operation")
        assertEquals(listOf("b1", "b2"), page.items.map { it.id })
        assertEquals(listOf("b1", "b2"), page.map { it.id }, "a page iterates its items")
        assertEquals("$origin/999/boards.json?page=2", page.next)
        assertTrue(page.hasNext)
        assertNull(page.totalCount, "Fizzy sends no X-Total-Count")
        client.close()
    }

    @Test
    fun anXTotalCountHeaderIsReported() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[${boardJson(1)}]", "X-Total-Count" to "42") }

        val page = client.forAccount("999").boards.listPage()

        assertEquals(42L, page.totalCount)
        assertEquals(1, recorded.urls.size)
        client.close()
    }

    @Test
    fun onlyANonNegativeDecimalTotalCountCounts() {
        assertEquals(42L, parsePageTotalCount(" 42 "))
        assertEquals(0L, parsePageTotalCount("0"))
        assertEquals(3_000_000_000L, parsePageTotalCount("3000000000"))
        assertNull(parsePageTotalCount(null))
        assertNull(parsePageTotalCount(""))
        assertNull(parsePageTotalCount("-1"))
        assertNull(parsePageTotalCount("+1"))
        assertNull(parsePageTotalCount("1.5"))
        assertNull(parsePageTotalCount("abc"))
        assertNull(parsePageTotalCount("99999999999999999999"))
    }

    @Test
    fun lastPageHasNoContinuation() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[${boardJson(1)}]") }

        val page = client.forAccount("999").boards.listPage()

        assertEquals(1, recorded.urls.size)
        assertEquals(1, page.items.size)
        assertNull(page.next)
        assertFalse(page.hasNext)
        client.close()
    }

    @Test
    fun anEmptyPageIsStillAPageWithItsContinuation() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]", "Link" to """</999/boards.json?page=2>; rel="next"""") }

        val page = client.forAccount("999").boards.listPage()

        assertTrue(page.items.isEmpty())
        assertTrue(page.hasNext, "an empty page does not end the read")
        client.close()
    }

    @Test
    fun theFirstPageSendsTheWalksQuery() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }

        client.forAccount("999").cards.listPage(ListCardsPageOptions(sortedBy = "newest"))
        client.forAccount("999").cards.searchPage("bug")

        assertEquals(listOf("$origin/999/cards.json?sorted_by=newest", "$origin/999/search.json?q=bug"), recorded.urls)
        assertEquals(listOf("ListCards", "SearchCards"), recorded.operations)
        client.close()
    }

    @Test
    fun followingAContinuationSendsExactlyOneRequestToThatUrlIgnoringFilters() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val continuation = "$origin/999/cards.json?page=2&sorted_by=oldest"

        val page = client.forAccount("999").cards
            .listPage(ListCardsPageOptions(sortedBy = "newest"), continuation = continuation)

        assertEquals(listOf(continuation), recorded.urls)
        assertEquals(listOf("ListCards"), recorded.operations)
        assertNull(page.next)
        client.close()
    }

    @Test
    fun anEmptyContinuationReadsTheFirstPage() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }

        client.forAccount("999").boards.listPage(continuation = "")

        assertEquals(listOf("$origin/999/boards.json"), recorded.urls)
        client.close()
    }

    @Test
    fun aRelativeNextLinkResolvesAgainstTheResponseUrl() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]", "Link" to """<boards.json?page=2>; rel="next"""") }

        val page = client.forAccount("999").boards.listPage()

        assertEquals("$origin/999/boards.json?page=2", page.next)
        client.close()
    }

    @Test
    fun aCrossOriginNextLinkIsRefusedAsTheWalkRefusesIt() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) {
            json("[${boardJson(1)}]", "Link" to """<https://user:pw-s3cret@evil.example.com/999/boards.json?page=2&signature=sig-s3cret>; rel="next"""")
        }

        val error = assertFailsWith<FizzyException.Validation> { client.forAccount("999").boards.listPage() }

        val message = error.message!!
        assertTrue(message.startsWith("Cross-origin pagination link rejected: https://evil.example.com"), message)
        // Only the origin: no signed query, path or userinfo reaches the message.
        assertFalse(message.contains("s3cret"), message)
        assertFalse(message.contains("/999/boards.json"), message)
        assertFalse(message.contains("user"), message)
        assertEquals(1, recorded.urls.size)
        client.close()
    }

    @Test
    fun aPageReadRedirectedOffTheOriginIsRefused() = runTest {
        // The first page redirects off the base URL's origin, where a page would
        // link within its own origin. The client refuses the redirect itself
        // (#266), so nothing is sent there and no next link is read from it.
        val recorded = Recorded()
        val client = mockClient(recorded) { request ->
            when (request.url.host) {
                "fizzy.do" -> respond(
                    content = "",
                    status = HttpStatusCode.Found,
                    headers = headersOf(HttpHeaders.Location, "https://elsewhere.example.com/999/boards.json"),
                )
                else -> json("[]", "Link" to """</999/boards.json?page=2>; rel="next"""")
            }
        }

        val error = assertFailsWith<FizzyException.Usage> { client.forAccount("999").boards.listPage() }

        assertEquals("Redirect off the Fizzy origin to https://elsewhere.example.com refused", error.message)
        assertEquals(listOf("$origin/999/boards.json"), recorded.urls)
        client.close()
    }

    /** Reaches the streaming walk, which no generated method calls. */
    private class FlowProbe(client: AccountClient) : BaseService(client) {
        fun boards(): Flow<String> = requestPaginatedAsFlow(
            OperationInfo("Boards", "ListBoards", "board", false, null, null),
            { httpGet("/boards.json", operationName = "ListBoards") },
        ) { listOf(it) }
    }

    /**
     * The first request redirects off the base URL's origin; the page there would link
     * within its own. The redirect is refused before anything is sent there (#266).
     */
    private fun redirectingOffOrigin(recorded: Recorded) = mockClient(recorded) { request ->
        when (request.url.host) {
            "fizzy.do" -> respond(
                content = "",
                status = HttpStatusCode.Found,
                headers = headersOf(HttpHeaders.Location, "https://elsewhere.example.com/999/boards.json"),
            )
            else -> json("[]", "Link" to """</999/boards.json?page=2>; rel="next"""")
        }
    }

    @Test
    fun theWalkRefusesARedirectOffTheOrigin() = runTest {
        val recorded = Recorded()
        val client = redirectingOffOrigin(recorded)

        val error = assertFailsWith<FizzyException.Usage> { client.forAccount("999").boards.list() }

        assertEquals("Redirect off the Fizzy origin to https://elsewhere.example.com refused", error.message)
        assertEquals(listOf("$origin/999/boards.json"), recorded.urls)
        client.close()
    }

    @Test
    fun theStreamingWalkRefusesARedirectOffTheOrigin() = runTest {
        val recorded = Recorded()
        val client = redirectingOffOrigin(recorded)

        val error = assertFailsWith<FizzyException.Usage> { FlowProbe(client.forAccount("999")).boards().toList() }

        assertEquals("Redirect off the Fizzy origin to https://elsewhere.example.com refused", error.message)
        assertEquals(listOf("$origin/999/boards.json"), recorded.urls)
        client.close()
    }

    @Test
    fun theStreamingWalkFollowsASameOriginNextLink() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { request ->
            when (request.url.parameters["page"]) {
                null -> json("[1]", "Link" to """<boards.json?page=2>; rel="next"""")
                else -> json("[2]")
            }
        }

        val bodies = FlowProbe(client.forAccount("999")).boards().toList()

        assertEquals(listOf("[1]", "[2]"), bodies)
        assertEquals(listOf("$origin/999/boards.json", "$origin/999/boards.json?page=2"), recorded.urls)
        client.close()
    }

    @Test
    fun crossOriginContinuationsAreRefusedBeforeAnyRequest() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val boards = client.forAccount("999").boards

        for (continuation in listOf(
            "https://evil.example.com/999/boards.json?page=2",
            "http://fizzy.do/999/boards.json?page=2",
            "https://fizzy.do:8443/999/boards.json?page=2",
            "https://fizzy.do.evil.example.com/999/boards.json?page=2",
            "https://fizzy.do@evil.example.com/999/boards.json?page=2",
        )) {
            val error = assertFailsWith<FizzyException.Usage>(continuation) { boards.listPage(continuation) }
            assertEquals("usage", error.code)
            // Only the origin is named: never the path, query or userinfo.
            assertFalse(error.message!!.contains("boards.json"), error.message)
            assertFalse(error.message!!.contains("fizzy.do@"), error.message)
        }
        assertEquals(emptyList(), recorded.urls)
        assertEquals(5, recorded.operations.size, "operation hooks still fire for a refused read")
        client.close()
    }

    @Test
    fun relativeContinuationsAreRefusedBeforeAnyRequest() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val boards = client.forAccount("999").boards

        for (continuation in listOf("/999/boards.json?page=2", "boards.json?page=2", "//fizzy.do/999/boards.json", "https://")) {
            val error = assertFailsWith<FizzyException.Usage>(continuation) { boards.listPage(continuation) }
            assertEquals("usage", error.code)
            assertFalse(error.message!!.contains("boards.json"), error.message)
        }
        assertEquals(emptyList(), recorded.urls)
        client.close()
    }

    @Test
    fun continuationsTheUrlParserRefusesAreNotAbsoluteUrls() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val boards = client.forAccount("999").boards

        val continuation = "https://fizzy.do:badport/999/boards.json"
        val error = assertFailsWith<FizzyException.Usage> { boards.listPage(continuation) }
        assertEquals("usage", error.code)
        assertTrue(error.message!!.contains("not an absolute URL"), error.message)
        assertEquals(emptyList(), recorded.urls)
        client.close()
    }

    @Test
    fun aContinuationWithAnEmptyHostIsRefusedBeforeAnyRequest() = runTest {
        // Ktor's Url reads an empty host as localhost, so against a localhost
        // base URL a hostless continuation would pass as same-origin and be
        // sent. The raw authority's host is checked before Url() runs.
        for ((baseUrl, continuation) in listOf(
            "https://fizzy.do" to "https://:443/999/boards.json",
            "https://localhost" to "https://:443/999/boards.json",
            "http://localhost:9876" to "http://:9876/999/boards.json",
            "http://localhost" to "http://@/999/boards.json",
            "http://localhost" to "http://user:pass@:80/999/boards.json",
        )) {
            val recorded = Recorded()
            val client = mockClient(recorded, baseUrl) { json("[]") }
            val error = assertFailsWith<FizzyException.Usage>("$baseUrl $continuation") {
                client.forAccount("999").boards.listPage(continuation)
            }
            assertEquals("usage", error.code)
            assertTrue(error.message!!.contains("not an absolute URL"), "$continuation: ${error.message}")
            assertEquals(emptyList(), recorded.urls, continuation)
            client.close()
        }
    }

    @Test
    fun aContinuationOnABracketedIpv6HostIsStillParsed() = runTest {
        // The port strip must not eat a bracketed IPv6 host: [::1]:8080 is a
        // host, so this is refused as a foreign origin, not as not absolute.
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val error = assertFailsWith<FizzyException.Usage> {
            client.forAccount("999").boards.listPage("http://[::1]:8080/999/boards.json")
        }
        assertTrue(error.message!!.contains("different origin"), error.message)
        assertEquals(emptyList(), recorded.urls)
        client.close()
    }

    @Test
    fun aCrossOriginRefusalNamesTheParsedOriginOnly() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val boards = client.forAccount("999").boards
        val continuation = "https://alice:hunter2@evil.example.com/999/SENTINELPATH/boards.json?token=SENTINELQUERY#SENTINELFRAG"

        val error = assertFailsWith<FizzyException.Usage> { boards.listPage(continuation) }
        val message = error.message!!
        assertEquals("Page continuation points to a different origin than the base URL: https://evil.example.com:443", message)
        for (secret in listOf("SENTINEL", "alice", "hunter2", "@")) {
            assertFalse(message.contains(secret), message)
        }
        assertEquals(emptyList(), recorded.urls)
        client.close()
    }

// README, "Single-page reads", step 2c: a continuation is scoped to the
    // path its call's own path parameters build.

    @Test
    fun aContinuationForAnotherColumnIsRefusedBeforeAnyRequest() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val cards = client.forAccount("999").cards

        val error = assertFailsWith<FizzyException.Usage> {
            cards.listColumnCardsPage("b1", "c1", "$origin/999/boards/b1/columns/c2/cards.json?page=2")
        }
        assertEquals("usage", error.code)
        assertFalse(error.message!!.contains("c2"), error.message)
        assertEquals(emptyList(), recorded.urls)
        client.close()
    }

    @Test
    fun aContinuationForAnotherAccountOrOperationIsRefusedBeforeAnyRequest() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val boards = client.forAccount("999").boards

        for (continuation in listOf(
            "$origin/1000/boards.json?page=2",
            "$origin/999/cards.json?page=2",
            "$origin/999/boards.json/?page=2",
            "$origin/999/boards%2Ejson?page=2",
        )) {
            assertFailsWith<FizzyException.Usage>(continuation) { boards.listPage(continuation) }
        }
        assertEquals(emptyList(), recorded.urls)
        client.close()
    }

    @Test
    fun aContinuationOnTheCallsOwnPathIsFollowedWithItsQuery() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val continuation = "$origin/999/boards/b1/columns/c1/cards.json?page=3"

        client.forAccount("999").cards.listColumnCardsPage("b1", "c1", continuation)

        assertEquals(listOf(continuation), recorded.urls)
        client.close()
    }

    @Test
    fun aSearchContinuationNeedsNoQuery() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val continuation = "$origin/999/search.json?q=bug&page=2"

        client.forAccount("999").cards.searchPage(continuation = continuation)

        assertEquals(listOf(continuation), recorded.urls)
        assertEquals(listOf("SearchCards"), recorded.operations)
        client.close()
    }

    @Test
    fun aSearchWithNeitherQueryNorContinuationIsAUsageErrorBeforeAnyRequest() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }

        for (continuation in listOf(null, "")) {
            val error = assertFailsWith<FizzyException.Usage> {
                client.forAccount("999").cards.searchPage(continuation = continuation)
            }
            assertEquals("usage", error.code)
        }
        assertEquals(emptyList(), recorded.urls)
        client.close()
    }

    @Test
    fun aBaseUrlWithAPathPrefixOrTrailingSlashFollowsItsOwnContinuation() = runTest {
        for (baseUrl in listOf("$origin/", "$origin/api", "$origin/api/", "$origin/api//")) {
            val recorded = Recorded()
            val client = mockClient(recorded, baseUrl) { request ->
                when (request.url.parameters["page"]) {
                    null -> json("[]", "Link" to """<boards.json?page=2>; rel="next"""")
                    else -> json("[]")
                }
            }
            val boards = client.forAccount("999").boards

            val next = boards.listPage().next!!
            boards.listPage(continuation = next)

            assertEquals(2, recorded.urls.size, baseUrl)
            assertEquals(recorded.urls[0] + "?page=2", recorded.urls[1], baseUrl)
            // And a continuation off the prefix is refused.
            val prefix = baseUrl.trimEnd('/').removePrefix(origin)
            if (prefix.isNotEmpty()) {
                assertFailsWith<FizzyException.Usage>(baseUrl) { boards.listPage(continuation = "$origin/999/boards.json?page=2") }
            }
            client.close()
        }
    }

    @Test
    fun originsCompareSchemeAndHostCaseInsensitivelyAndTheEffectivePort() = runTest {
        assertTrue(isSameOrigin("https://fizzy.do:443/999/boards.json", origin))
        assertTrue(isSameOrigin("HTTPS://Fizzy.do/999/boards.json", origin))
        assertTrue(isSameOrigin("https://fizzy.do?page=2", origin))
        assertTrue(isSameOrigin("http://localhost:80/x", "http://localhost"))
        assertFalse(isSameOrigin("https://fizzy.do:8443/x", origin))
        assertFalse(isSameOrigin("http://fizzy.do/x", origin))
        assertFalse(isSameOrigin("https://fizzy.do:80/x", origin))
        assertFalse(isSameOrigin("https://evil.example.com/x", origin))
        assertFalse(isSameOrigin("https://user@fizzy.do/x", origin))
        assertFalse(isSameOrigin("/999/boards.json", origin))
        assertFalse(isSameOrigin("fizzy.do/999/boards.json", origin))
        assertFalse(isSameOrigin("//fizzy.do/999/boards.json", origin))
        assertFalse(isSameOrigin("https://", origin))
        assertFalse(isSameOrigin("https://:443/x", origin))

        val recorded = Recorded()
        val client = mockClient(recorded) { json("[]") }
        val boards = client.forAccount("999").boards
        boards.listPage(continuation = "https://fizzy.do:443/999/boards.json?page=2")
        boards.listPage(continuation = "HTTPS://Fizzy.do/999/boards.json?page=3")
        assertEquals(2, recorded.urls.size)
        client.close()
    }

    @Test
    fun aNextLinkInASecondLinkFieldIsRead() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { request ->
            when (request.url.parameters["page"]) {
                null -> respond(
                    content = "[${boardJson(1)}]",
                    status = HttpStatusCode.OK,
                    headers = headersOf(
                        HttpHeaders.ContentType to listOf(ContentType.Application.Json.toString()),
                        "Link" to listOf("""</999/boards.json?page=1>; rel="first"""", """</999/boards.json?page=2>; rel="next""""),
                    ),
                )
                else -> json("[${boardJson(2)}]")
            }
        }
        val boards = client.forAccount("999").boards

        assertEquals("$origin/999/boards.json?page=2", boards.listPage().next)
        assertEquals(listOf("b1", "b2"), boards.list().map { it.id })
        val truncated = boards.list(PaginationOptions(maxItems = 1))
        assertTrue(truncated.meta.truncated, "the first page's next link in a second field counts")
        client.close()
    }

    @Test
    fun aContinuationRoundTripsAsAPlainString() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { request ->
            when (request.url.parameters["page"]) {
                null -> json("[${boardJson(1)}]", "Link" to """</999/boards.json?page=2>; rel="next"""")
                else -> json("[${boardJson(2)}]")
            }
        }
        val boards = client.forAccount("999").boards

        val saved: String = boards.listPage().next!!
        val second = boards.listPage(continuation = String(saved.toCharArray()))

        assertEquals(listOf("b2"), second.items.map { it.id })
        assertEquals(listOf("$origin/999/boards.json", "$origin/999/boards.json?page=2"), recorded.urls)
        client.close()
    }

    @Test
    fun theWalkFollowsTheSameResolvedNextLink() = runTest {
        // One code path: a relative Link the page read resolves under the
        // response's directory is the page the walk fetches next.
        val recorded = Recorded()
        val client = mockClient(recorded) { request ->
            when (request.url.parameters["page"]) {
                null -> json("[${boardJson(1)}]", "Link" to """<boards.json?page=2>; rel="next"""")
                else -> json("[${boardJson(2)}]")
            }
        }

        val all = client.forAccount("999").boards.list()

        assertEquals(listOf("b1", "b2"), all.map { it.id })
        assertEquals(listOf("$origin/999/boards.json", "$origin/999/boards.json?page=2"), recorded.urls)
        client.close()
    }

    // =========================================================================
    // Redirects and configure: a relative next resolves against the URL that
    // answered (ported from basecamp-sdk's PageReadTest). Redirects off the
    // origin are refused outright here (#266), so upstream's cross-origin
    // next-link variants are covered by the refusal tests above.
    // =========================================================================

    @Test
    fun aSameOriginRedirectResolvesNextAgainstTheUrlThatAnswered() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { request ->
            if (request.url.encodedPath == "/999/boards.json") {
                respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "$origin/999/moved/boards.json"))
            } else {
                json("[${boardJson(1)}]", "Link" to """<boards.json?page=2>; rel="next"""")
            }
        }

        val page = client.forAccount("999").boards.listPage()

        assertEquals(listOf("$origin/999/boards.json", "$origin/999/moved/boards.json"), recorded.urls)
        assertEquals("$origin/999/moved/boards.json?page=2", page.next)
        client.close()
    }

    @Test
    fun theWalkResolvesNextAgainstASameOriginRedirectTarget() = runTest {
        val recorded = Recorded()
        val client = mockClient(recorded) { request ->
            when {
                request.url.encodedPath == "/999/boards.json" ->
                    respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "$origin/999/moved/boards.json"))
                request.url.parameters["page"] == null ->
                    json("[${boardJson(1)}]", "Link" to """<boards.json?page=2>; rel="next"""")
                else -> json("[${boardJson(2)}]")
            }
        }

        val all = client.forAccount("999").boards.list()

        assertEquals(listOf("b1", "b2"), all.map { it.id })
        assertEquals(
            listOf("$origin/999/boards.json", "$origin/999/moved/boards.json", "$origin/999/moved/boards.json?page=2"),
            recorded.urls,
        )
        client.close()
    }

    @Test
    fun theWalkResolvesALaterPagesNextAgainstThatPagesRedirectTarget() = runTest {
        // Page 2 is redirected on the origin; its relative next resolves
        // against where page 2 answered, not against page 1 or the base.
        val recorded = Recorded()
        val client = mockClient(recorded) { request ->
            val page = request.url.parameters["page"]
            when {
                page == null -> json("[${boardJson(1)}]", "Link" to """<boards.json?page=2>; rel="next"""")
                request.url.encodedPath == "/999/boards.json" ->
                    respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "$origin/999/moved/boards.json?page=$page"))
                page == "2" -> json("[${boardJson(2)}]", "Link" to """<boards.json?page=3>; rel="next"""")
                else -> json("[${boardJson(3)}]")
            }
        }

        val all = client.forAccount("999").boards.list()

        assertEquals(listOf("b1", "b2", "b3"), all.map { it.id })
        assertEquals("$origin/999/moved/boards.json?page=3", recorded.urls.last())
        client.close()
    }

    @Test
    fun theWalkRefusesALaterPageRedirectedOffTheOrigin() = runTest {
        // Upstream's later-page cross-origin case: page 2 is redirected to another
        // origin, whose relative Link would resolve there. Fizzy refuses the redirect
        // itself (#266), so nothing is sent off the origin and page 3 is never read.
        val recorded = Recorded()
        val client = mockClient(recorded) { request ->
            when {
                request.url.host != "fizzy.do" ->
                    json("[${boardJson(2)}]", "Link" to """</999/boards.json?page=3>; rel="next"""")
                request.url.parameters["page"] == null ->
                    json("[${boardJson(1)}]", "Link" to """</999/boards.json?page=2>; rel="next"""")
                else ->
                    respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "https://other.example/999/boards.json?page=2"))
            }
        }

        val error = assertFailsWith<FizzyException.Usage> { client.forAccount("999").boards.list() }

        assertEquals("Redirect off the Fizzy origin to https://other.example refused", error.message)
        assertEquals(listOf("$origin/999/boards.json", "$origin/999/boards.json?page=2"), recorded.urls)
        client.close()
    }

    /** Moves only the first request into another directory on the same origin. */
    private fun movingFirst(): RequestOptions {
        var runs = 0
        return RequestOptions(configure = { if (++runs == 1) url.encodedPath = "/999/moved/boards.json" })
    }

    private fun relativeNextClient(recorded: Recorded) = mockClient(recorded) { request ->
        when (request.url.parameters["page"]) {
            null -> json("[${boardJson(1)}]", "Link" to """<boards.json?page=2>; rel="next"""")
            else -> json("[${boardJson(2)}]")
        }
    }

    @Test
    fun aPagesNextResolvesAgainstTheUrlConfigureSent() = runTest {
        val recorded = Recorded()
        val client = relativeNextClient(recorded)

        val page = client.forAccount("999").boards.listPage(requestOptions = movingFirst())

        assertEquals(listOf("$origin/999/moved/boards.json"), recorded.urls)
        assertEquals("$origin/999/moved/boards.json?page=2", page.next)
        client.close()
    }

    @Test
    fun theWalkResolvesNextAgainstTheUrlConfigureSent() = runTest {
        val recorded = Recorded()
        val client = relativeNextClient(recorded)

        val all = client.forAccount("999").boards.list(requestOptions = movingFirst())

        assertEquals(listOf("b1", "b2"), all.map { it.id })
        assertEquals(listOf("$origin/999/moved/boards.json", "$origin/999/moved/boards.json?page=2"), recorded.urls)
        client.close()
    }

    @Test
    fun aPageSnapshotsItsItems() {
        val source = mutableListOf(1, 2)
        val page = Page(source, null, null)

        source += 3
        source[0] = 9

        assertEquals(listOf(1, 2), page.items)
        assertEquals(listOf(1, 2), page.toList())
        assertEquals(Page(listOf(1, 2), null, null), page)
        assertEquals(Page(listOf(1, 2), null, null).hashCode(), page.hashCode())
        assertFalse(Page(listOf(1, 2), "https://fizzy.do/999/boards.json?page=2", null) == page)
    }

    @Test
    fun pageHasNextFollowsNext() {
        assertTrue(Page(listOf(1), "https://fizzy.do/999/boards.json?page=2", null).hasNext)
        assertFalse(Page(listOf(1), null, null).hasNext)
        assertFalse(Page(emptyList<Int>(), null, null).hasNext)
    }

    @Test
    fun resolveUrlFollowsRfc3986() {
        val base = "https://h.example/999/boards.json?page=1#frag"
        fun r(ref: String) = BaseService.resolveUrl(base, ref)
        assertEquals("https://other.example/x", r("https://other.example/x"))
        assertEquals("https://other.example/x", r("//other.example/x"))
        assertEquals("https://h.example/999/boards.json?page=2", r("/999/boards.json?page=2"))
        assertEquals("https://h.example/999/boards.json?page=2", r("boards.json?page=2"))
        assertEquals("https://h.example/999/boards.json?page=2", r("?page=2"))
        assertEquals("https://h.example/other.json", r("../other.json"))
        assertEquals("https://h.example/999/a/c", r("./a/b/../c"))
        assertEquals("https://h.example/x", r("/../x"))
        assertEquals("https://h.example/x", BaseService.resolveUrl("https://h.example", "x"))
        assertEquals("https://h.example/x?q", BaseService.resolveUrl("https://h.example?a", "x?q"))
    }
}
