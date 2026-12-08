package com.basecamp.fizzy

import com.basecamp.fizzy.auth.CookieAuth
import com.basecamp.fizzy.auth.MagicLinkFlow
import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.identity
import com.basecamp.fizzy.generated.services.CreateBoardBody
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.*
import io.ktor.client.plugins.api.createClientPlugin
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.client.request.setBody
import io.ktor.http.*
import io.ktor.http.content.OutgoingContent
import io.ktor.http.content.TextContent
import io.ktor.util.AttributeKey
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

private typealias HttpRequestBuilderBlock = io.ktor.client.request.HttpRequestBuilder.() -> Unit

/**
 * Per-call request options (basecamp-sdk SPEC.md §13 "Per-Call Request Options"),
 * ported from basecamp-sdk's Kotlin RequestOptionsTest onto Fizzy operations.
 */
class RequestOptionsTest {

    private enum class Tag { First, Second }

    private val tagKey = AttributeKey<Tag>("TestTag")

    private val board = """{"id":"1","name":"B","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://x/1"}"""
    private val identity = """{"id":"1","name":"U","email_address":"u@example.com","accounts":[]}"""

    private val jsonHeaders = headersOf(HttpHeaders.ContentType, "application/json")

    /** Everything the engine saw, plus what an app plugin read from each request's attributes. */
    private class Seen {
        val requests = mutableListOf<HttpRequestData>()
        val pluginTags = mutableListOf<Any?>()
    }

    /** An app-owned HttpClient whose plugin reads a value from each request's attributes, over [engine]. */
    private fun appClient(seen: Seen, engine: MockEngine, cookie: Boolean = false): FizzyClient {
        val key = tagKey
        val http = HttpClient(engine) {
            install(createClientPlugin("TagProbe") {
                onRequest { request, _ -> seen.pluginTags.add(request.attributes.getOrNull(key)) }
            })
        }
        return FizzyClient {
            if (cookie) auth(CookieAuth("session-1")) else accessToken("test-token")
            baseUrl = "http://localhost:3000"
            httpClient = http
        }
    }

    private fun engine(seen: Seen, vararg responses: (MockRequestHandleScope).() -> HttpResponseData): MockEngine {
        var i = 0
        return MockEngine { request ->
            seen.requests.add(request)
            val r = responses.getOrElse(i++) { responses.last() }
            r()
        }
    }

    private fun ok(body: String): MockRequestHandleScope.() -> HttpResponseData =
        { respond(body, HttpStatusCode.OK, jsonHeaders) }

    private val unavailable: MockRequestHandleScope.() -> HttpResponseData =
        { respond("", HttpStatusCode.ServiceUnavailable, jsonHeaders) }

    private val tagged = RequestOptions.Default
        .with(tagKey, Tag.Second)
        .withHeader("X-Request-Tag", "tag")

    @Test
    fun valuesAndHeadersReachEveryRetryAttempt() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, unavailable, ok(board)))
        client.forAccount("12345").boards.get("1", requestOptions = tagged)

        assertEquals(2, seen.requests.size)
        for (r in seen.requests) {
            assertEquals("tag", r.headers["X-Request-Tag"])
            assertEquals(Tag.Second, r.attributes[tagKey])
            assertSame(tagged, r.attributes[RequestOptions.Key])
        }
        assertEquals(listOf<Any?>(Tag.Second, Tag.Second), seen.pluginTags)
    }

    @Test
    fun valuesAndHeadersReachEveryPageOfAWalk() = runTest {
        val seen = Seen()
        val page1: MockRequestHandleScope.() -> HttpResponseData = {
            respond("[$board]", HttpStatusCode.OK, headersOf(
                HttpHeaders.ContentType to listOf("application/json"),
                "Link" to listOf("</12345/boards.json?page=2>; rel=\"next\""),
            ))
        }
        val client = appClient(seen, engine(seen, page1, unavailable, ok("[$board]")))
        val result = client.forAccount("12345").boards.list(requestOptions = tagged)

        assertEquals(2, result.size)
        // page 1, page 2's 503, page 2's retry
        assertEquals(3, seen.requests.size)
        assertTrue(seen.requests.all { it.headers["X-Request-Tag"] == "tag" })
        assertTrue(seen.requests.all { it.attributes[tagKey] == Tag.Second })
        assertEquals(3, seen.pluginTags.count { it == Tag.Second })
    }

    @Test
    fun aPageReadAndItsContinuationEachCarryOptions() = runTest {
        val seen = Seen()
        val page1: MockRequestHandleScope.() -> HttpResponseData = {
            respond("[$board]", HttpStatusCode.OK, headersOf(
                HttpHeaders.ContentType to listOf("application/json"),
                "Link" to listOf("</12345/boards.json?page=2>; rel=\"next\""),
            ))
        }
        val client = appClient(seen, engine(seen, page1, unavailable, ok("[$board]")))
        val boards = client.forAccount("12345").boards
        val first = boards.listPage(requestOptions = tagged)
        val second = boards.listPage(continuation = first.next.toString(), requestOptions = tagged)

        assertEquals(1, second.items.size)
        // page 1, the continuation's 503, its retry
        assertEquals(3, seen.requests.size)
        assertEquals("page=2", seen.requests[2].url.encodedQuery)
        assertTrue(seen.requests.all { it.headers["X-Request-Tag"] == "tag" })
        assertEquals(listOf<Any?>(Tag.Second, Tag.Second, Tag.Second), seen.pluginTags)
    }

    @Test
    fun aRefusedHeaderOnAContinuationSendsNothing() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok("[]")))
        assertFailsWith<FizzyException.Usage> {
            client.forAccount("12345").boards.listPage(
                continuation = "http://localhost:3000/12345/boards.json?page=2",
                requestOptions = RequestOptions.Default.withHeader("Authorization", "Bearer x"),
            )
        }
        assertEquals(0, seen.requests.size)
    }

    @Test
    fun aClientScopedOperationCarriesOptions() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(identity)))
        client.forAccount("12345").identity.me(requestOptions = tagged)
        val r = seen.requests.single()
        assertEquals("/my/identity.json", r.url.encodedPath)
        assertEquals("tag", r.headers["X-Request-Tag"])
        assertEquals(Tag.Second, r.attributes[tagKey])
    }

    @Test
    fun mutationAndVoidOperationsCarryOptions() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board), { respond("", HttpStatusCode.NoContent) }))
        val account = client.forAccount("12345")
        account.boards.create(CreateBoardBody(name = "B"), requestOptions = tagged)
        account.boards.delete("1", requestOptions = tagged)

        assertEquals(2, seen.requests.size)
        assertTrue(seen.requests.all { it.headers["X-Request-Tag"] == "tag" })
        assertTrue(seen.requests.all { it.attributes[tagKey] == Tag.Second })
        // The SDK's own Content-Type still goes out on the POST.
        assertEquals(ContentType.Application.Json, seen.requests[0].body.contentType?.withoutParameters())
    }

    @Test
    fun theMagicLinkFlowForwardsOptionsToEachCall() = runTest {
        val seen = Seen()
        val engine = MockEngine { request ->
            seen.requests += request
            when (request.url.encodedPath) {
                "/session.json" -> respond("""{"pending_authentication_token":"p"}""", HttpStatusCode.Created, jsonHeaders)
                "/session/magic_link.json" -> respond("""{"session_token":"st","requires_signup_completion":true}""", HttpStatusCode.OK, jsonHeaders)
                else -> respond("", HttpStatusCode.NoContent)
            }
        }
        val flow = MagicLinkFlow(baseUrl = "http://localhost:3000", engine = engine)
        flow.requestMagicLink("a@example.com", requestOptions = tagged)
        val session = flow.redeemMagicLink("ABC", requestOptions = tagged)
        flow.completeSignup(session.sessionToken, "A", requestOptions = tagged)
        flow.close()

        assertEquals(3, seen.requests.size)
        assertTrue(seen.requests.all { it.headers["X-Request-Tag"] == "tag" })
        assertTrue(seen.requests.all { it.attributes[tagKey] == Tag.Second })
        // The flow's own cookie still rides on the redeem.
        assertEquals("pending_authentication_token=p", seen.requests[1].headers[HttpHeaders.Cookie])
    }

    @Test
    fun configureRunsOnEveryAttemptAfterTheSdksHeaders() = runTest {
        val seen = Seen()
        val authSeenByConfigure = mutableListOf<String?>()
        val client = appClient(seen, engine(seen, unavailable, ok(board)))
        val options = RequestOptions(configure = {
            authSeenByConfigure.add(headers[HttpHeaders.Authorization])
            headers["X-Configured"] = "yes"
        })
        client.forAccount("12345").boards.get("1", requestOptions = options)

        assertEquals(listOf<String?>("Bearer test-token", "Bearer test-token"), authSeenByConfigure)
        assertTrue(seen.requests.all { it.headers["X-Configured"] == "yes" })
    }

    @Test
    fun configureMayOverrideAnOwnedHeader() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board)))
        client.forAccount("12345").boards.get("1", requestOptions = RequestOptions(configure = {
            headers[HttpHeaders.UserAgent] = "app-chosen"
            headers[HttpHeaders.Cookie] = "app=1"
        }))
        val r = seen.requests.single()
        assertEquals("app-chosen", r.headers[HttpHeaders.UserAgent])
        assertEquals("app=1", r.headers[HttpHeaders.Cookie])
    }

    @Test
    fun aThrowingConfigureSurfacesRawAndIsNotRetried() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board)))
        var runs = 0
        // Not assertSame: coroutine stack-trace recovery may hand back a copy of
        // the exception, so the type and message are what identify it.
        val thrown = assertFailsWith<IllegalStateException> {
            client.forAccount("12345").boards.get("1", requestOptions = RequestOptions(configure = {
                runs++
                throw IllegalStateException("app bug")
            }))
        }
        assertEquals("app bug", thrown.message)
        assertEquals(1, runs, "a throwing configure must not be retried")
        assertEquals(0, seen.requests.size)
    }

    @Test
    fun ownedHeadersAreRefusedBeforeAnyRequestInAnyCase() = runTest {
        for (name in listOf("Authorization", "authorization", "USER-AGENT", "accept", "Content-type", "Cookie", "COOKIE")) {
            for (cookieAuth in listOf(false, true)) {
                val seen = Seen()
                val client = appClient(seen, engine(seen, ok("[]")), cookie = cookieAuth)
                val e = assertFailsWith<FizzyException.Usage>("$name cookieAuth=$cookieAuth") {
                    client.forAccount("12345").boards.list(requestOptions = RequestOptions.Default.withHeader(name, "x"))
                }
                assertEquals("usage", e.code)
                assertEquals(0, seen.requests.size, name)
            }
        }
    }

    @Test
    fun transportHeadersAreRefusedAsUsageBeforeAnyRequest() = runTest {
        for (name in listOf("Host", "content-length", "Transfer-Encoding", "connection", "Keep-Alive", "upgrade", "Expect", "te", "Trailer")) {
            val seen = Seen()
            val client = appClient(seen, engine(seen, ok("[]")))
            val e = assertFailsWith<FizzyException.Usage>(name) {
                client.forAccount("12345").boards.list(requestOptions = RequestOptions.Default.withHeader(name, "0"))
            }
            assertEquals("usage", e.code)
            assertEquals(0, seen.requests.size, name)
        }
    }

    @Test
    fun unsafeHeadersAreRefusedBeforeAnyRequest() = runTest {
        val bad = listOf(
            "X-Request-Tag" to "a\r\nX-Injected: 1",
            "X-Request-Tag" to "a\nb",
            "X-Request-Tag" to "a\u0000b",
            "X-Request-Tag" to "a\u0001b",
            "X-Request-Tag" to "a\u007fb",
            "X Bad" to "v",
            "X-Bad:" to "v",
            "" to "v",
        )
        for ((name, value) in bad) {
            val seen = Seen()
            val client = appClient(seen, engine(seen, ok("[]")))
            assertFailsWith<FizzyException.Usage>("$name=$value") {
                client.forAccount("12345").boards.list(requestOptions = RequestOptions(headers = mapOf(name to value)))
            }
            assertEquals(0, seen.requests.size, "$name=$value")
        }
    }

    @Test
    fun aHorizontalTabInAValueIsSent() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board)))
        client.forAccount("12345").boards.get("1", requestOptions = RequestOptions.Default.withHeader("X-Request-Tag", "a\tb"))
        assertEquals("a\tb", seen.requests.single().headers["X-Request-Tag"])
    }

    @Test
    fun headerNamesDifferingOnlyByCaseAreRefusedBeforeAnyRequest() = runTest {
        val cases = listOf(
            RequestOptions(headers = mapOf("X-Trace" to "a", "x-trace" to "b")),
            RequestOptions.Default.withHeader("X-Trace", "a").withHeader("X-TRACE", "b"),
        )
        for (options in cases) {
            val seen = Seen()
            val client = appClient(seen, engine(seen, ok("[]")))
            val e = assertFailsWith<FizzyException.Usage>(options.toString()) {
                client.forAccount("12345").boards.list(requestOptions = options)
            }
            assertEquals("usage", e.code)
            assertEquals(0, seen.requests.size, options.toString())
        }
    }

    @Test
    fun headersAreCopiedWhenTheOptionsAreBuilt() = runTest {
        val mutable = mutableMapOf("X-Request-Tag" to "before")
        val options = RequestOptions(headers = mutable)
        mutable["X-Request-Tag"] = "after"
        mutable["Authorization"] = "Bearer someone-else"
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board)))
        client.forAccount("12345").boards.get("1", requestOptions = options)
        val r = seen.requests.single()
        assertEquals("before", r.headers["X-Request-Tag"])
        assertEquals("Bearer test-token", r.headers[HttpHeaders.Authorization])
    }

    @Test
    fun configureMayNotChangeTheMethod() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board)))
        val e = assertFailsWith<FizzyException.Usage> {
            client.forAccount("12345").boards.get("1", requestOptions = RequestOptions(configure = { method = HttpMethod.Delete }))
        }
        assertEquals("usage", e.code)
        assertEquals(0, seen.requests.size)
    }

    @Test
    fun configureMayNotMoveTheRequestToAnotherOrigin() = runTest {
        val moves: List<HttpRequestBuilderBlock> = listOf(
            { url.host = "evil.example" },
            { url.protocol = URLProtocol.HTTPS },
            { url.port = 3001 },
            { url.takeFrom("https://evil.example/x.json") },
        )
        for ((i, move) in moves.withIndex()) {
            val seen = Seen()
            val client = appClient(seen, engine(seen, ok(board)))
            val e = assertFailsWith<FizzyException.Usage>("move $i") {
                client.forAccount("12345").boards.get("1", requestOptions = RequestOptions(configure = move))
            }
            assertEquals("usage", e.code)
            assertEquals(0, seen.requests.size, "move $i must send nothing")
        }
    }

    @Test
    fun configureMayChangeAnythingButTheOrigin() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board)))
        client.forAccount("12345").boards.get("1", requestOptions = RequestOptions(configure = {
            url.host = "LOCALHOST"
            url.port = 3000
            url.parameters.append("trace", "1")
        }))
        val sent = seen.requests.single().url
        assertEquals("1", sent.parameters["trace"])
        assertEquals(3000, sent.port)
    }

    @Test
    fun aConfigureThatMovesTheOriginOnARetryIsRefusedOnThatAttempt() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, unavailable, ok(board)))
        var runs = 0
        assertFailsWith<FizzyException.Usage> {
            client.forAccount("12345").boards.get("1", requestOptions = RequestOptions(configure = {
                if (++runs == 2) url.host = "evil.example"
            }))
        }
        assertEquals(2, runs)
        assertEquals(1, seen.requests.size, "the moved retry must not be sent")
    }

    /** The API origin 302s to [location]; anything else gets the board. */
    private fun redirectingEngine(seen: Seen, location: String): MockEngine = MockEngine { request ->
        seen.requests.add(request)
        if (!request.url.encodedPath.contains("elsewhere")) {
            respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, location))
        } else {
            respond(board, HttpStatusCode.OK, jsonHeaders)
        }
    }

    private fun redirectClient(seen: Seen, location: String, injected: Boolean): FizzyClient {
        val engine = redirectingEngine(seen, location)
        return if (injected) appClient(seen, engine) else FizzyClient {
            accessToken("test-token")
            baseUrl = "http://localhost:3000"
            this.engine = engine
        }
    }

    @Test
    fun aCrossOriginRedirectIsNeverFollowedWithOptions() = runTest {
        // Fizzy refuses every redirect off the API origin (on its own client and a
        // caller's alike), so caller headers and configure can never cross one.
        for (injected in listOf(false, true)) {
            for (options in listOf(tagged, RequestOptions(configure = { headers["X-API-Key"] = "secret" }))) {
                val seen = Seen()
                val client = redirectClient(seen, "http://other.example:4000/elsewhere.json", injected)
                assertFailsWith<FizzyException.Usage>("injected=$injected") {
                    client.forAccount("12345").boards.get("1", requestOptions = options)
                }
                assertEquals(1, seen.requests.size, "the cross-origin hop must not be sent (injected=$injected)")
            }
        }
    }

    @Test
    fun aSameOriginRedirectKeepsCallerHeadersValuesAndConfigure() = runTest {
        for (injected in listOf(false, true)) {
            val seen = Seen()
            val client = redirectClient(seen, "http://localhost:3000/12345/elsewhere.json", injected)
            client.forAccount("12345").boards.get("1", requestOptions = tagged.withConfigure { headers["X-API-Key"] = "secret" })
            assertEquals(2, seen.requests.size)
            val hop = seen.requests[1]
            assertEquals("tag", hop.headers["X-Request-Tag"], "injected=$injected")
            assertEquals("secret", hop.headers["X-API-Key"], "injected=$injected")
            assertEquals(Tag.Second, hop.attributes[tagKey], "injected=$injected")
            assertEquals("Bearer test-token", hop.headers[HttpHeaders.Authorization], "injected=$injected")
        }
    }

    @Test
    fun aRelativeLocationResolvesAgainstTheUrlConfigureSent() = runTest {
        // configure moves only the first request into another directory; the
        // server answers there with a relative Location, which must resolve
        // against the URL it answered, not the one the SDK built.
        for (injected in listOf(false, true)) {
            val seen = Seen()
            val engine = MockEngine { request ->
                seen.requests.add(request)
                if (request.url.encodedPath == "/12345/moved/1.json") {
                    respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "next.json"))
                } else {
                    respond(board, HttpStatusCode.OK, jsonHeaders)
                }
            }
            val client = if (injected) appClient(seen, engine) else FizzyClient {
                accessToken("test-token")
                baseUrl = "http://localhost:3000"
                this.engine = engine
            }
            var runs = 0
            client.forAccount("12345").boards.get("1", requestOptions = RequestOptions(configure = {
                if (++runs == 1) url.encodedPath = "/12345/moved/1.json"
            }))
            assertEquals(
                listOf("/12345/moved/1.json", "/12345/moved/next.json"),
                seen.requests.map { it.url.encodedPath },
                "injected=$injected",
            )
            assertEquals(2, runs, "configure runs on the hop too (injected=$injected)")
        }
    }

    /**
     * Wraps a non-empty body and derives X-Hop-Count from the one it finds, recording
     * what it found: run on its own output, it would wrap twice and count "+1+1". Only
     * configure sets X-Hop-Count, so a hop carrying configure's output shows it.
     */
    private fun transformingOptions(entered: MutableList<Pair<String, String?>>) = RequestOptions(
        configure = {
            val count = headers["X-Hop-Count"]
            val text = when (val current = body) {
                is String -> current
                is TextContent -> current.text
                else -> null
            }
            entered += (text ?: "") to count
            headers["X-Hop-Count"] = "${count ?: ""}+1"
            if (!text.isNullOrEmpty()) setBody("<$text>")
        },
    )

    private fun sentText(request: HttpRequestData): String =
        (request.body as? TextContent)?.text
            ?: (request.body as? OutgoingContent.ByteArrayContent)?.bytes()?.decodeToString()
            ?: ""

    @Test
    fun aPostAnsweredWithARedirectIsSentOnceTransformedOnce() = runTest {
        // Kotlin follows only GET and HEAD (as Ktor's HttpRedirect did), so a POST's
        // 307, 308 or 303 is never re-sent: the one request carries configure's
        // output exactly once, and the redirect comes back to the caller.
        for (injected in listOf(false, true)) {
            for (status in listOf(HttpStatusCode.TemporaryRedirect, HttpStatusCode.PermanentRedirect, HttpStatusCode.SeeOther)) {
                val label = "${status.value} injected=$injected"
                val seen = Seen()
                val engine = MockEngine { request ->
                    seen.requests.add(request)
                    if (request.url.encodedPath.endsWith("/next")) {
                        respond(board, HttpStatusCode.Created, jsonHeaders)
                    } else {
                        respond("", status, headersOf(HttpHeaders.Location, "/12345/next"))
                    }
                }
                val client = if (injected) appClient(seen, engine) else FizzyClient {
                    accessToken("test-token")
                    baseUrl = "http://localhost:3000"
                    this.engine = engine
                }
                val entered = mutableListOf<Pair<String, String?>>()
                val outcome = runCatching {
                    client.forAccount("12345").boards.create(CreateBoardBody(name = "B"), requestOptions = transformingOptions(entered))
                }
                val answer = assertIs<FizzyException.Api>(outcome.exceptionOrNull(), "$label: the redirect is the answer, not a board")
                assertEquals(status.value, answer.httpStatus, label)
                val request = seen.requests.single()
                assertEquals(HttpMethod.Post, request.method, label)
                assertEquals(listOf("+1"), request.headers.getAll("X-Hop-Count"), label)
                val sdkBody = entered.single().first
                assertTrue(sdkBody.startsWith("{"), "$label: configure saw the SDK's body: $sdkBody")
                assertNull(entered.single().second, label)
                assertEquals("<$sdkBody>", sentText(request), label)
            }
        }
    }

    @Test
    fun configureTransformsEachRedirectHopOfAGetOnce() = runTest {
        // A GET through a 307, a 308 and a 303: each hop is built afresh and dressed
        // afresh, so the derived header is derived once per hop.
        for (injected in listOf(false, true)) {
            val seen = Seen()
            val hops = mapOf(
                "/12345/a" to (HttpStatusCode.PermanentRedirect to "/12345/b"),
                "/12345/b" to (HttpStatusCode.SeeOther to "/12345/c"),
            )
            val engine = MockEngine { request ->
                seen.requests.add(request)
                val path = request.url.encodedPath
                val hop = if (seen.requests.size == 1) HttpStatusCode.TemporaryRedirect to "/12345/a" else hops[path]
                if (hop != null) {
                    respond("", hop.first, headersOf(HttpHeaders.Location, hop.second))
                } else {
                    respond(board, HttpStatusCode.OK, jsonHeaders)
                }
            }
            val client = if (injected) appClient(seen, engine) else FizzyClient {
                accessToken("test-token")
                baseUrl = "http://localhost:3000"
                this.engine = engine
            }
            val entered = mutableListOf<Pair<String, String?>>()
            client.forAccount("12345").boards.get("1", requestOptions = transformingOptions(entered))
            assertEquals(4, seen.requests.size, "injected=$injected")
            assertEquals(listOf("/12345/a", "/12345/b", "/12345/c"), seen.requests.drop(1).map { it.url.encodedPath }, "injected=$injected")
            assertEquals(List<List<String>?>(4) { listOf("+1") }, seen.requests.map { it.headers.getAll("X-Hop-Count") }, "injected=$injected")
            assertEquals(List<Pair<String, String?>>(4) { "" to null }, entered, "injected=$injected")
            assertTrue(seen.requests.all { it.method == HttpMethod.Get && sentText(it).isEmpty() }, "injected=$injected")
        }
    }

    @Test
    fun emptyOptionsChangeNothing() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board)))
        val account = client.forAccount("12345")
        account.boards.get("1")
        account.boards.get("1", requestOptions = RequestOptions.Default)
        account.boards.get("1", requestOptions = RequestOptions())

        assertEquals(3, seen.requests.size)
        val first = seen.requests[0]
        for (r in seen.requests) {
            assertEquals(first.url, r.url)
            assertEquals(first.method, r.method)
            assertEquals(first.headers.entries().map { it.key to it.value }.toSet(),
                r.headers.entries().map { it.key to it.value }.toSet())
            assertNull(r.attributes.getOrNull(RequestOptions.Key))
        }
    }

    @Test
    fun valuesNeverReachTheWire() = runTest {
        val secretKey = AttributeKey<String>("TestSecret")
        val secret = "s3cret-value-never-sent"
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board)))
        client.forAccount("12345").boards.create(
            CreateBoardBody(name = "B"),
            requestOptions = RequestOptions.Default.with(secretKey, secret),
        )

        val r = seen.requests.single()
        assertEquals(secret, r.attributes[secretKey])
        assertFalse(r.headers.entries().any { (k, v) -> secret in k || v.any { secret in it } })
        assertFalse(secret in r.url.toString())
        val body = (r.body as? TextContent)?.text ?: (r.body as? OutgoingContent.ByteArrayContent)?.bytes()?.decodeToString()
        assertFalse(body != null && secret in body)
        assertFalse(secret in RequestOptions.Default.with(secretKey, secret).toString())
    }

    @Test
    fun optionsDoNotPersistPastTheCall() = runTest {
        val seen = Seen()
        val client = appClient(seen, engine(seen, ok(board)))
        val account = client.forAccount("12345")
        account.boards.get("1", requestOptions = tagged)
        account.boards.get("1")

        assertEquals("tag", seen.requests[0].headers["X-Request-Tag"])
        assertNull(seen.requests[1].headers["X-Request-Tag"])
        assertNull(seen.requests[1].attributes.getOrNull(tagKey))
        assertEquals(listOf<Any?>(Tag.Second, null), seen.pluginTags)
    }

    @Test
    fun theCompanionWithStartsFromTheDefault() {
        val o = RequestOptions.with(tagKey, Tag.First)
        assertEquals(Tag.First, o[tagKey])
        assertTrue(o.headers.isEmpty())
    }

    @Test
    fun withIsImmutableAndReplacesSameKey() {
        val a = RequestOptions.Default.with(tagKey, Tag.First)
        val b = a.with(tagKey, Tag.Second)
        assertEquals(Tag.First, a[tagKey])
        assertEquals(Tag.Second, b[tagKey])
        assertEquals(1, b.keys.size)
        assertTrue(RequestOptions.Default.isEmpty)
        assertFalse(a.isEmpty)
    }
}
