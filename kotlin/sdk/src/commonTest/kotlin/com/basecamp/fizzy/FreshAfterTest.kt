package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.cards
import com.basecamp.fizzy.generated.sessions
import com.basecamp.fizzy.generated.services.CreateCardBody
import com.basecamp.fizzy.generated.services.UpdateBoardBody
import io.ktor.client.engine.mock.*
import io.ktor.client.network.sockets.ConnectTimeoutException
import io.ktor.client.plugins.HttpRequestTimeoutException
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.http.*
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * README, "Read-your-writes tokens": the jar, what reads carry, and `require`.
 * Ported from basecamp-sdk's Kotlin FreshAfterTest onto Fizzy's boards.
 */
class FreshAfterTest {

    private val json = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString())

    private fun headers(vararg pairs: Pair<String, String>): Headers = Headers.build {
        append(HttpHeaders.ContentType, ContentType.Application.Json.toString())
        pairs.forEach { (name, value) -> append(name, value) }
    }

    private fun boardJson(id: Long = 1, name: String = "P") =
        """{"id":"$id","name":"$name","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://app.fizzy.do/12345/boards/$id"}"""

    private fun client(handler: MockRequestHandler): FizzyClient = FizzyClient {
        accessToken("test-token")
        engine = MockEngine(handler)
    }

    // -- The jar --

    @Test
    fun aTokenLivesFifteenSeconds() {
        val client = client { respondOk() }
        var t = 1_000L
        client.freshAfter.now = { t }
        client.freshAfter.absorb("v1.a")
        t += 14_999
        assertEquals(listOf("v1.a"), client.freshAfter.tokens())
        t += 1
        assertEquals(emptyList(), client.freshAfter.tokens())
        client.close()
    }

    @Test
    fun theJarKeepsTheNewestFourTokens() {
        val client = client { respondOk() }
        listOf("v1.a", "v1.b", "v1.c", "v1.d", "v1.e").forEach(client.freshAfter::absorb)
        assertEquals(listOf("v1.b", "v1.c", "v1.d", "v1.e"), client.freshAfter.tokens())
        client.close()
    }

    @Test
    fun absorbTokensAndClear() {
        val client = client { respondOk() }
        val jar = client.freshAfter
        jar.absorb("v1.a")
        jar.absorb("v1.b")
        jar.absorb("v1.a") // an equal token replaces the older entry
        assertEquals(listOf("v1.b", "v1.a"), jar.tokens())
        jar.clear()
        assertEquals(emptyList(), jar.tokens())
        client.close()
    }

    @Test
    fun absorbRefusesATokenOutsideTheGrammar() {
        val client = client { respondOk() }
        for (bad in listOf("", "has space", "a,b", "x".repeat(513), "é")) {
            assertFailsWith<FizzyException.Usage>(bad) { client.freshAfter.absorb(bad) }
        }
        client.freshAfter.absorb("x".repeat(512))
        assertEquals(1, client.freshAfter.tokens().size)
        client.close()
    }

    // -- What a read carries --

    @Test
    fun aReadCarriesLiveTokensOldestFirstWithNoCache() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            respond(boardJson(), HttpStatusCode.OK, json)
        }
        client.freshAfter.absorb("v1.a")
        client.freshAfter.absorb("v1.b")
        client.forAccount("12345").boards.get("1")
        assertEquals(listOf("v1.a, v1.b"), sent.single().headers.getAll("Fresh-After"))
        assertEquals(listOf("no-cache"), sent.single().headers.getAll(HttpHeaders.CacheControl))
        client.close()
    }

    @Test
    fun aReadWithNoLiveTokenCarriesNothing() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            respond(boardJson(), HttpStatusCode.OK, json)
        }
        client.forAccount("12345").boards.get("1")
        assertNull(sent.single().headers["Fresh-After"])
        assertNull(sent.single().headers[HttpHeaders.CacheControl])
        client.close()
    }

    @Test
    fun theHeaderDropsTheOldestPast2048Bytes() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            respond(boardJson(), HttpStatusCode.OK, json)
        }
        // Four 512-byte tokens join to 2,054 bytes: the oldest goes.
        val tokens = listOf('a', 'b', 'c', 'd').map { c -> c.toString().repeat(512) }
        tokens.forEach(client.freshAfter::absorb)
        client.forAccount("12345").boards.get("1")
        assertEquals(tokens.drop(1).joinToString(", "), sent.single().headers["Fresh-After"])
        assertEquals(4, client.freshAfter.tokens().size, "the cap trims the header, not the jar")
        client.close()
    }

    @Test
    fun omitCarriesNoTokensButStillCaptures() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            respond(boardJson(), HttpStatusCode.OK, headers("Fresh-After" to "v1.read"))
        }
        client.freshAfter.absorb("v1.a")
        client.forAccount("12345").boards.get("1", RequestOptions.with(FreshnessMode.Key, FreshnessMode.Omit))
        assertNull(sent.single().headers["Fresh-After"])
        assertNull(sent.single().headers[HttpHeaders.CacheControl])
        // Captured beside v1.a: a newer token replaces no older one.
        assertEquals(listOf("v1.a", "v1.read"), client.freshAfter.tokens())
        client.close()
    }

    @Test
    fun aWriteCarriesNoTokens() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            respond(boardJson(), HttpStatusCode.OK, json)
        }
        client.freshAfter.absorb("v1.a")
        client.forAccount("12345").boards.update("1", UpdateBoardBody(name = "P"))
        assertNull(sent.single().headers["Fresh-After"])
        client.close()
    }

    // -- Capture --

    @Test
    fun serialWritesKeepBothTokens() = runTest {
        var n = 0
        val client = client { respond(boardJson(), HttpStatusCode.OK, headers("Fresh-After" to "v1.w${++n}")) }
        val boards = client.forAccount("12345").boards
        boards.update("1", UpdateBoardBody(name = "P"))
        boards.update("1", UpdateBoardBody(name = "P"))
        // A newer token replaces no older one: both are held, oldest first.
        assertEquals(listOf("v1.w1", "v1.w2"), client.freshAfter.tokens())
        client.close()
    }

    @Test
    fun twoOverlappingWritesAnsweredInReverseOrderKeepBothTokens() = runTest {
        val firstArrived = CompletableDeferred<Unit>()
        val secondAnswered = CompletableDeferred<Unit>()
        val client = client { request ->
            val body = (request.body as io.ktor.http.content.OutgoingContent.ByteArrayContent).bytes().decodeToString()
            if ("first" in body) {
                firstArrived.complete(Unit)
                secondAnswered.await()
                respond(boardJson(), HttpStatusCode.OK, headers("Fresh-After" to "v1.first"))
            } else {
                firstArrived.await()
                respond(boardJson(), HttpStatusCode.OK, headers("Fresh-After" to "v1.second"))
                    .also { secondAnswered.complete(Unit) }
            }
        }
        val boards = client.forAccount("12345").boards
        val first = async { boards.update("1", UpdateBoardBody(name = "first")) }
        val second = async { boards.update("1", UpdateBoardBody(name = "second")) }
        first.await()
        second.await()
        // Both tokens are held, whichever arrived first.
        assertEquals(setOf("v1.first", "v1.second"), client.freshAfter.tokens().toSet())
        client.close()
    }

    @Test
    fun aTokenFromACacheOnlyReadIsNeverCaptured() = runTest {
        val client = client { respond(boardJson(), HttpStatusCode.OK, headers("Fresh-After" to "v1.cached")) }
        runCatching {
            client.forAccount("12345").boards.get("1", RequestOptions.with(CachePolicy.Key, CachePolicy.CacheOnly))
        }
        assertEquals(emptyList(), client.freshAfter.tokens())
        client.close()
    }

    @Test
    fun aMalformedOrRepeatedFreshAfterIsIgnored() = runTest {
        var reply = 0
        val client = client {
            reply++
            val h = when (reply) {
                1 -> headers("Fresh-After" to "has space")
                else -> headers("Fresh-After" to "v1.a", "Fresh-After" to "v1.b")
            }
            respond(boardJson(), HttpStatusCode.OK, h)
        }
        val boards = client.forAccount("12345").boards
        boards.update("1", UpdateBoardBody(name = "P"))
        boards.update("1", UpdateBoardBody(name = "P"))
        assertEquals(emptyList(), client.freshAfter.tokens())
        client.close()
    }

    @Test
    fun aReadAnsweredInvalidDropsNothing() = runTest {
        // No server sends Freshness: invalid; it is unknown like any other
        // value, and the next read still carries the tokens.
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            respond(boardJson(), HttpStatusCode.OK, headers("Freshness" to "invalid"))
        }
        client.freshAfter.absorb("v1.a")
        client.freshAfter.absorb("v1.b")
        client.forAccount("12345").boards.get("1")
        client.forAccount("12345").boards.get("1")
        assertEquals(listOf("v1.a", "v1.b"), client.freshAfter.tokens())
        assertEquals("v1.a, v1.b", sent[1].headers["Fresh-After"])
        client.close()
    }

    @Test
    fun aResponseFromAnotherOriginIsNeitherCapturedNorJudged() = runTest {
        // An app executor that followed a redirect off the API origin reports
        // where the answer came from: that answer tells the client nothing.
        val client = FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { _ ->
                ExecutorResponse(
                    200,
                    headersOf(
                        HttpHeaders.ContentType to listOf(ContentType.Application.Json.toString()),
                        "Fresh-After" to listOf("v1.foreign"),
                        "Freshness" to listOf("invalid"),
                    ),
                    boardJson().encodeToByteArray(),
                    url = "https://storage.example.com/12345/boards/1",
                )
            }
        }
        client.freshAfter.absorb("v1.a")
        val boards = client.forAccount("12345").boards
        boards.update("1", UpdateBoardBody(name = "P"))
        boards.get("1")
        assertEquals(listOf("v1.a"), client.freshAfter.tokens())
        client.close()
    }

    @Test
    fun accountClientsShareOneJar() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            if (request.method != HttpMethod.Get) {
                respond(boardJson(), HttpStatusCode.OK, headers("Fresh-After" to "v1.w"))
            } else {
                respond(boardJson(), HttpStatusCode.OK, json)
            }
        }
        client.forAccount("12345").boards.update("1", UpdateBoardBody(name = "P"))
        client.forAccount("67890").boards.get("1")
        assertEquals("v1.w", sent.last().headers["Fresh-After"])
        client.close()
    }

    // -- The ETag store (Fizzy's, which basecamp-sdk's Kotlin lacks; rules as in the Go port) --

    private fun storeClient(handler: MockRequestHandler): FizzyClient = FizzyClient {
        accessToken("test-token")
        enableCache = true
        engine = MockEngine(handler)
    }

    @Test
    fun aStaleReadIsReturnedButNeverStored() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = storeClient { request ->
            sent += request
            when (++n) {
                1 -> respond(boardJson(name = "Stale"), HttpStatusCode.OK, headers("ETag" to "\"v1\"", "Freshness" to "stale"))
                else -> respond(boardJson(name = "Fresh"), HttpStatusCode.OK, headers("ETag" to "\"v2\""))
            }
        }
        val boards = client.forAccount("12345").boards
        assertEquals("Stale", boards.get("1").name)
        boards.get("1")
        assertNull(sent[1].headers[HttpHeaders.IfNoneMatch], "nothing was stored to revalidate")
        client.close()
    }

    @Test
    fun aStale304AnswersFromItsEntryWithoutStoringBack() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = storeClient { request ->
            sent += request
            when (++n) {
                1 -> respond(boardJson(name = "Stored"), HttpStatusCode.OK, headers("ETag" to "\"v1\""))
                2 -> respond("", HttpStatusCode.NotModified, headersOf("ETag" to listOf("\"v2\""), "Freshness" to listOf("stale")))
                else -> respond("", HttpStatusCode.NotModified, headersOf("ETag", "\"v1\""))
            }
        }
        val boards = client.forAccount("12345").boards
        boards.get("1")
        assertEquals("Stored", boards.get("1").name, "the stale 304 answers from the entry it validated")
        boards.get("1")
        assertEquals("\"v1\"", sent[2].headers[HttpHeaders.IfNoneMatch], "the stale 304's ETag was not stored back")
        client.close()
    }

    @Test
    fun requireOverARevalidated304ReadsThe304sFreshness() = runTest {
        var freshness = "fresh"
        var n = 0
        val client = storeClient { _ ->
            if (++n == 1) {
                respond(boardJson(), HttpStatusCode.OK, headers("ETag" to "\"v1\"", "Freshness" to "fresh"))
            } else {
                respond("", HttpStatusCode.NotModified, headersOf("ETag" to listOf("\"v1\""), "Freshness" to listOf(freshness)))
            }
        }
        val boards = client.forAccount("12345").boards
        boards.get("1")
        assertEquals("1", boards.get("1", require).id, "a fresh 304 confirms the stored answer")
        freshness = "stale"
        val e = assertFailsWith<NotConfirmedException> { boards.get("1", require) }
        assertEquals("stale", e.freshness)
        // A cache-only answer asked nothing of the server: unknown.
        val cached = assertFailsWith<NotConfirmedException> {
            boards.get("1", require.with(CachePolicy.Key, CachePolicy.CacheOnly))
        }
        assertEquals("unknown", cached.freshness)
        client.close()
    }

    // -- require --

    private val require = RequestOptions.with(FreshnessMode.Key, FreshnessMode.Require)

    @Test
    fun requirePassesAFreshRead() = runTest {
        val client = client { respond(boardJson(), HttpStatusCode.OK, headers("Freshness" to "fresh")) }
        assertEquals("1", client.forAccount("12345").boards.get("1", require).id)
        client.close()
    }

    @Test
    fun requireFailsAStaleOrUnmarkedReadOnce() = runTest {
        for ((freshness, expected) in listOf("stale" to "stale", "invalid" to "unknown", null to "unknown", "Fresh" to "unknown")) {
            var requests = 0
            val client = client {
                requests++
                respond(boardJson(), HttpStatusCode.OK, if (freshness == null) json else headers("Freshness" to freshness))
            }
            val e = assertFailsWith<NotConfirmedException> { client.forAccount("12345").boards.get("1", require) }
            assertEquals(expected, e.freshness)
            assertEquals(200, e.httpStatus)
            assertEquals("not_confirmed", e.code)
            assertEquals(1, requests, "a not-confirmed read is never resent")
            client.close()
        }
    }

    @Test
    fun requireCountsAnOffOriginFreshAsUnknown() = runTest {
        val client = FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { _ ->
                ExecutorResponse(
                    200,
                    headersOf(
                        HttpHeaders.ContentType to listOf(ContentType.Application.Json.toString()),
                        "Freshness" to listOf("fresh"),
                    ),
                    boardJson().encodeToByteArray(),
                    url = "https://replica.example.com/12345/boards/1",
                )
            }
        }
        val e = assertFailsWith<NotConfirmedException> { client.forAccount("12345").boards.get("1", require) }
        assertEquals("unknown", e.freshness)
        client.close()
    }

    @Test
    fun requireCountsACallersOnlyIfCachedAsUnknown() = runTest {
        val client = client { respond(boardJson(), HttpStatusCode.OK, headers("Freshness" to "fresh", "Fresh-After" to "v1.cached")) }
        val e = assertFailsWith<NotConfirmedException> {
            client.forAccount("12345").boards.get("1", require.withHeader("Cache-Control", "only-if-cached"))
        }
        assertEquals("unknown", e.freshness, "a cache's answer confirms nothing, whatever it says")
        assertEquals(emptyList(), client.freshAfter.tokens(), "nor is its token a new write")
        client.close()
    }

    @Test
    fun aTokenIsCapturedEvenWhenTheBodyFailsToArrive() = runTest {
        val client = client {
            val cut = io.ktor.utils.io.ByteChannel()
            cut.cancel(kotlinx.io.IOException("connection reset mid-body"))
            respond(cut, HttpStatusCode.OK, headers("Fresh-After" to "v1.written"))
        }
        assertFailsWith<Exception> { client.forAccount("12345").boards.update("1", UpdateBoardBody(name = "x")) }
        assertEquals(listOf("v1.written"), client.freshAfter.tokens(), "the headers arrived: the write's token is kept")
        client.close()
    }

    @Test
    fun requireOnAWalkFailsOnTheFirstNonFreshPage() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            if (request.url.parameters["page"] == null) {
                respond(
                    "[${boardJson(1)}]", HttpStatusCode.OK,
                    headers(
                        "Freshness" to "fresh",
                        "Link" to "<https://app.fizzy.do/12345/boards.json?page=2>; rel=\"next\"",
                    ),
                )
            } else {
                respond("[${boardJson(2)}]", HttpStatusCode.OK, headers("Freshness" to "stale"))
            }
        }
        val e = assertFailsWith<NotConfirmedException> { client.forAccount("12345").boards.list(requestOptions = require) }
        assertEquals("stale", e.freshness)
        assertEquals(2, sent.size)
        assertTrue(sent.all { it.method == HttpMethod.Get })
        client.close()
    }
}

/**
 * README, "Idempotency keys": the key, per-origin support, retry, the probe
 * and the refusals. Ported from basecamp-sdk's Kotlin IdempotencyKeyTest onto
 * Fizzy's cards (CreateCard keyed, CloseCard idempotent) and boards.
 */
class IdempotencyKeyTest {

    private fun cardJson(id: Long = 7) =
        """{"id":"$id","number":$id,"title":"T","status":"active","has_attachments":false,"closed":false,"postponed":false,"golden":false,"created_at":"2026-01-01T00:00:00Z","url":"https://app.fizzy.do/1/cards/$id"}"""

    private val personJson = """{"id":"1","name":"Test User","email_address":"test@example.com","accounts":[]}"""

    private val boardJson =
        """{"id":"3","name":"P","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://app.fizzy.do/1/boards/3"}"""

    private val v7Key = Regex("\"[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\"")

    private val honoured = "Idempotency-Key-Honored" to "?1"

    private fun h(vararg pairs: Pair<String, String>): Headers = Headers.build {
        append(HttpHeaders.ContentType, ContentType.Application.Json.toString())
        pairs.forEach { (name, value) -> append(name, value) }
    }

    private fun refusal(code: String) = """{"error":"Idempotency refusal","code":"$code"}"""

    private fun client(handler: MockRequestHandler): FizzyClient = FizzyClient {
        accessToken("test-token")
        engine = MockEngine(handler)
    }

    private fun MockRequestHandleScope.created() = respond(cardJson(), HttpStatusCode.Created, h())

    private val body = CreateCardBody(title = "T", boardId = "2")

    private fun keyOf(request: HttpRequestData): String? = request.headers["Idempotency-Key"]

    // -- The key --

    @Test
    fun aMintedKeyIsAVersion7UuidCarryingItsMintTime() {
        val ms = 0x0190f3c27b1eL
        assertEquals("\"0190f3c2-7b1e-7fff-bfff-ffffffffffff\"", IdempotencyKeys.mint(ms, ByteArray(10) { -1 }))
        assertEquals("\"0190f3c2-7b1e-7000-8000-000000000000\"", IdempotencyKeys.mint(ms, ByteArray(10)))
        // Only the version nibble and the variant's two bits replace random bits.
        assertEquals("\"0190f3c2-7b1e-7234-9678-9abcdef01234\"",
            IdempotencyKeys.mint(ms, byteArrayOf(0x12, 0x34, 0x56, 0x78, 0x9a.toByte(), 0xbc.toByte(), 0xde.toByte(), 0xf0.toByte(), 0x12, 0x34)))
        val minted = IdempotencyKeys.mint(nowMillis = 1_700_000_000_123L)
        assertTrue(v7Key.matches(minted), minted)
        assertEquals(1_700_000_000_123L, minted.substring(1, 9).plus(minted.substring(10, 14)).toLong(16))
    }

    @Test
    fun aCreateCarriesAMintedKeyAndA503IsFinalWhileSupportIsUnknown() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            respond("unavailable", HttpStatusCode.ServiceUnavailable)
        }
        val before = currentWallMillis()
        val e = assertFailsWith<FizzyException.Api> { client.forAccount("1").cards.create(body) }
        val after = currentWallMillis()
        assertEquals(1, sent.size, "no retry and no probe: a 503 is an answer the server gave on purpose")
        val key = sent.single().headers.getAll("Idempotency-Key")!!.single()
        assertTrue(v7Key.matches(key), "minted key: $key")
        assertTrue(key.substring(1, 9).plus(key.substring(10, 14)).toLong(16) in before..after, "minted at the call's first send")
        assertEquals(key, e.idempotencyKey)
        client.close()
    }

    @Test
    fun readsIdempotentPostsAndPutsCarryNoKey() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            if (request.url.encodedPath.contains("/boards/")) respond(boardJson, HttpStatusCode.OK, h()) else respond("", HttpStatusCode.NoContent)
        }
        client.forAccount("1").cards.close(7)
        client.forAccount("1").boards.update("3", UpdateBoardBody(name = "P"))
        assertEquals(listOf(null, null), sent.map { keyOf(it) })
        client.close()
    }

    // -- Support, per origin --

    @Test
    fun anHonouredOriginRetriesUnderOneKeyPerCallAndAccountClientsShareIt() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = client { request ->
            sent += request
            when (++n) {
                1 -> respond(boardJson, HttpStatusCode.OK, h(honoured))
                2 -> respond("unavailable", HttpStatusCode.ServiceUnavailable)
                3 -> respond(cardJson(), HttpStatusCode.Created, h(honoured))
                else -> respond(cardJson(), HttpStatusCode.Created, h(honoured))
            }
        }
        client.forAccount("1").boards.get("3")
        // Another account client of the same client: the support is the client's.
        client.forAccount("2").cards.create(body)
        client.forAccount("2").cards.create(body)
        assertEquals(4, sent.size, "the first create retried its 503")
        assertEquals(keyOf(sent[1]), keyOf(sent[2]), "one key on every attempt of a call")
        assertNotEquals(keyOf(sent[2]), keyOf(sent[3]), "a new key for the next call")
        client.close()
    }

    @Test
    fun anHonouredCreatesA503WaitsItsRetryAfter() = runTest {
        var n = 0
        val client = client { _ ->
            when (++n) {
                1 -> respond(boardJson, HttpStatusCode.OK, h(honoured))
                2 -> respond(refusal("idempotency_unavailable"), HttpStatusCode.ServiceUnavailable, h(honoured, "Retry-After" to "7"))
                else -> respond(cardJson(), HttpStatusCode.Created, h(honoured))
            }
        }
        client.forAccount("1").boards.get("3")
        val start = testScheduler.currentTime
        client.forAccount("1").cards.create(body)
        assertEquals(3, n)
        assertTrue(testScheduler.currentTime - start >= 7_000, "waited the 503's Retry-After, not the backoff")
        client.close()
    }

    @Test
    fun a2xxWithoutTheHeaderWithdrawsSupport() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = client { request ->
            sent += request
            when (++n) {
                1 -> respond(boardJson, HttpStatusCode.OK, h(honoured))
                2 -> respond(boardJson, HttpStatusCode.OK, h())
                else -> respond("unavailable", HttpStatusCode.ServiceUnavailable)
            }
        }
        client.forAccount("1").boards.get("3")
        client.forAccount("1").boards.get("3")
        assertFailsWith<FizzyException.Api> { client.forAccount("1").cards.create(body) }
        assertEquals(3, sent.size, "not honoured any more: the 503 is final")
        client.close()
    }

    @Test
    fun anErrorStatusWithoutTheHeaderChangesNothing() = runTest {
        var n = 0
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            when (++n) {
                1 -> respond(boardJson, HttpStatusCode.OK, h(honoured))
                2 -> respond("{}", HttpStatusCode.NotFound, h())
                3 -> respond("unavailable", HttpStatusCode.ServiceUnavailable)
                else -> created()
            }
        }
        client.forAccount("1").boards.get("3")
        assertFailsWith<FizzyException.NotFound> { client.forAccount("1").boards.get("3") }
        client.forAccount("1").cards.create(body)
        assertEquals(4, sent.size, "still honoured: the create retried its 503")
        client.close()
    }

    @Test
    fun aNotModifiedSetsSupportWithTheHeaderAndWithdrawsNothingWithout() = runTest {
        val client = client { request ->
            if (request.headers["X-Step"] == "1") respond("", HttpStatusCode.NotModified, h(honoured))
            else respond("", HttpStatusCode.NotModified, h())
        }
        val http = client.forAccount("1").httpClient
        val url = "${client.config.baseUrl}/1/boards/3"
        assertTrue(http.idempotency.unknown)
        http.requestWithRetry(HttpMethod.Get, url, requestOptions = RequestOptions.Default.withHeader("X-Step", "1"))
        assertTrue(http.idempotency.honoured, "a 304 carrying ?1 sets support")
        http.requestWithRetry(HttpMethod.Get, url)
        assertTrue(http.idempotency.honoured, "a 304 without the header is not a 2xx: it withdraws nothing")
        client.close()
    }

    @Test
    fun aResponseFromAnotherOriginTellsNothing() = runTest {
        val seen = mutableListOf<ExecutorRequest>()
        val client = FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { request ->
                seen += request
                ExecutorResponse(
                    201, h(honoured), cardJson().encodeToByteArray(),
                    url = "https://elsewhere.example.com/1/cards",
                )
            }
        }
        val cards = client.forAccount("1").cards
        cards.create(body)
        cards.create(body)
        assertEquals(listOf(false, false), seen.map { it.idempotent })
        client.close()
    }

    @Test
    fun underAnAppExecutorAKeyedCreateIsIdempotentWhileHonouredWithItsRetryBlock() = runTest {
        val seen = mutableListOf<ExecutorRequest>()
        var n = 0
        val client = FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { request ->
                seen += request
                when (++n) {
                    1 -> ExecutorResponse(201, h(), cardJson().encodeToByteArray())
                    // A revalidated 2xx is a 304 answered with a stored response's
                    // headers: honoured by its own header, withdrawing nothing without one.
                    2 -> ExecutorResponse(200, h(honoured), boardJson.encodeToByteArray())
                    3 -> ExecutorResponse(200, h(), boardJson.encodeToByteArray(), notModified = true)
                    else -> ExecutorResponse(201, h(), cardJson().encodeToByteArray())
                }
            }
        }
        val account = client.forAccount("1")
        account.cards.create(body)
        account.boards.get("3")
        account.boards.get("3")
        account.cards.create(body)
        assertEquals(false, seen[0].idempotent)
        assertEquals(1, seen[0].retryPolicy.maxAttempts)
        assertEquals(true, seen[3].idempotent)
        assertTrue(seen[3].retryPolicy.maxAttempts > 1, "the operation's declared retry block")
        assertEquals(setOf(429, 503), seen[3].retryPolicy.retryOn)
        assertTrue(v7Key.matches(seen[3].headers["Idempotency-Key"]!!))
        client.close()
    }

    @Test
    fun underAnAppExecutorAWriteFlaggedNotModifiedStillWithdrawsSupport() = runTest {
        val seen = mutableListOf<ExecutorRequest>()
        var n = 0
        val client = FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { request ->
                seen += request
                when (++n) {
                    1 -> ExecutorResponse(200, h(honoured), boardJson.encodeToByteArray())
                    // notModified counts on a GET answered 2xx only: on a
                    // create's 201 it is the executor's mistake, and the 2xx
                    // without the header withdraws support.
                    2 -> ExecutorResponse(201, h(), cardJson().encodeToByteArray(), notModified = true)
                    else -> ExecutorResponse(201, h(), cardJson().encodeToByteArray())
                }
            }
        }
        val account = client.forAccount("1")
        account.boards.get("3")
        account.cards.create(body)
        account.cards.create(body)
        assertEquals(true, seen[1].idempotent, "honoured by the read")
        assertEquals(false, seen[2].idempotent, "withdrawn by the flagged 201")
        client.close()
    }

    // -- The probe --

    @Test
    fun aLostResponseSendsOneBareProbeAndItsErrorCarriesTheKey() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = client { request ->
            sent += request
            when (++n) {
                1 -> throw java.io.IOException("connection reset")
                // The probe's own token is not captured: it captures nothing but support.
                else -> respond(personJson, HttpStatusCode.OK, h("Fresh-After" to "v1.probe"))
            }
        }
        client.freshAfter.absorb("v1.mine")
        val e = assertFailsWith<FizzyException.Network> {
            client.forAccount("1").cards.create(body, requestOptions = RequestOptions.Default.withHeader("X-Trace", "t-1"),
            )
        }
        assertEquals(2, sent.size)
        val probe = sent[1]
        assertEquals(HttpMethod.Get, probe.method)
        assertEquals("/my/identity.json", probe.url.encodedPath)
        assertNull(probe.headers["Fresh-After"], "the probe carries no Fresh-After")
        assertNull(probe.headers["Idempotency-Key"])
        assertNull(probe.headers["X-Trace"], "none of the create's options")
        assertEquals(listOf("v1.mine"), client.freshAfter.tokens())
        assertEquals(keyOf(sent[0]), e.idempotencyKey)
        assertEquals(false, e.retryable, "a create's lost answer is not resent blind")
        client.close()
    }

    @Test
    fun aProbeThatAdvertisesResendsTheCreateUnderTheSameKey() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = client { request ->
            sent += request
            when (++n) {
                1 -> throw java.io.IOException("connection reset")
                2 -> respond(personJson, HttpStatusCode.OK, h(honoured))
                else -> created()
            }
        }
        client.forAccount("1").cards.create(body)
        assertEquals(3, sent.size)
        assertEquals(HttpMethod.Post, sent[2].method)
        assertEquals(keyOf(sent[0]), keyOf(sent[2]))
        client.close()
    }

    @Test
    fun noProbeAfterAStatusAConnectFailureOrARequestTimeout() = runTest {
        // A status is an answer, never a lost response; a connection never made
        // sent nothing; a request timeout is a failure this client never resends.
        fun f(name: String, answer: MockRequestHandleScope.(HttpRequestData) -> HttpResponseData) = name to answer
        val failures = listOf(
            f("500") { respond("", HttpStatusCode.InternalServerError) },
            f("502") { respond("", HttpStatusCode.BadGateway) },
            f("504") { respond("", HttpStatusCode.GatewayTimeout) },
            f("429") { respond("", HttpStatusCode.TooManyRequests) },
            f("connect") { throw ConnectTimeoutException("connect timeout") },
            f("request timeout") { request -> throw HttpRequestTimeoutException(request.url.toString(), 1000L) },
        )
        for ((name, answer) in failures) {
            val sent = mutableListOf<HttpRequestData>()
            val client = client { request ->
                sent += request
                if (request.method == HttpMethod.Get) respond(personJson, HttpStatusCode.OK, h(honoured)) else answer(request)
            }
            val e = assertFailsWith<FizzyException>(name) { client.forAccount("1").cards.create(body) }
            assertEquals(listOf(HttpMethod.Post), sent.map { it.method }, "$name sends no probe")
            assertEquals(keyOf(sent[0]), e.idempotencyKey, name)
            client.close()
        }
    }

    @Test
    fun noProbeWhenTheClientNeverRetries() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = FizzyClient {
            accessToken("test-token")
            enableRetry = false
            engine = MockEngine { request ->
                sent += request
                if (request.method == HttpMethod.Get) respond(personJson, HttpStatusCode.OK, h(honoured))
                else throw java.io.IOException("connection reset")
            }
        }
        val e = assertFailsWith<FizzyException.Network> { client.forAccount("1").cards.create(body) }
        assertEquals(listOf(HttpMethod.Post), sent.map { it.method }, "a call that cannot resend sends no probe")
        assertEquals(keyOf(sent[0]), e.idempotencyKey)
        assertEquals(false, e.retryable)
        client.close()
    }

    @Test
    fun underAnAppExecutorAKeyedCreatesNetworkErrorIsNotRetryableAndCarriesTheKey() = runTest {
        val seen = mutableListOf<ExecutorRequest>()
        val client = FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { request ->
                seen += request
                throw ExecutorException.Timeout()
            }
        }
        val e = assertFailsWith<FizzyException.Network> { client.forAccount("1").cards.create(body) }
        assertEquals(1, seen.size, "no probe under an app executor")
        assertEquals(seen[0].headers["Idempotency-Key"], e.idempotencyKey)
        assertEquals(false, e.retryable)
        // A read's executor timeout stays retryable and names no key.
        val read = assertFailsWith<FizzyException.Network> { client.forAccount("1").boards.get("3") }
        assertEquals(true, read.retryable)
        assertNull(read.idempotencyKey)
        client.close()
    }

    /** A client whose app executor wraps a [DefaultExecutor] over [handler]. */
    private fun wrappedClient(seen: MutableList<ExecutorRequest>, handler: MockRequestHandler): Pair<FizzyClient, DefaultExecutor> {
        val inner = DefaultExecutor {
            accessToken("test-token")
            engine = MockEngine(handler)
        }
        return FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { request -> seen += request; inner.execute(request) }
        } to inner
    }

    @Test
    fun overAWrappedDefaultExecutorAHonouredKeyedCreatesLostResponseIsResentUnderItsKey() = runTest {
        val seen = mutableListOf<ExecutorRequest>()
        val sent = mutableListOf<HttpRequestData>()
        var lost = 0
        val (client, inner) = wrappedClient(seen) { request ->
            sent += request
            when {
                request.method == HttpMethod.Get -> respond(boardJson, HttpStatusCode.OK, h(honoured))
                lost++ == 0 -> throw java.io.IOException("connection reset")
                else -> created()
            }
        }
        client.forAccount("1").boards.get("3")
        client.forAccount("1").cards.create(body)
        val posts = sent.filter { it.method == HttpMethod.Post }
        assertEquals(2, posts.size, "the lost create is resent once by the stack")
        assertTrue(v7Key.matches(keyOf(posts[0])!!))
        assertEquals(keyOf(posts[0]), keyOf(posts[1]), "under the same key")
        assertEquals(2, seen.size, "one execute per call: the resend is the stack's")
        assertEquals(true, seen[1].idempotent)
        assertTrue(sent.none { it.url.encodedPath == "/my/identity.json" }, "no probe")
        client.close()
        inner.close()
    }

    @Test
    fun overAWrappedDefaultExecutorALostCreateWhileSupportIsUnknownIsSentOnceWithNoProbe() = runTest {
        val seen = mutableListOf<ExecutorRequest>()
        val sent = mutableListOf<HttpRequestData>()
        val (client, inner) = wrappedClient(seen) { request ->
            sent += request
            throw java.io.IOException("connection reset")
        }
        val e = assertFailsWith<FizzyException.Network> { client.forAccount("1").cards.create(body) }
        assertEquals(1, sent.size, "neither resent nor probed")
        assertEquals(false, seen.single().idempotent)
        assertEquals(keyOf(sent[0]), e.idempotencyKey)
        assertEquals(false, e.retryable)
        client.close()
        inner.close()
    }

    @Test
    fun overAWrappedDefaultExecutorOnlyAKeyedCreateIsResentAfterALostResponse() = runTest {
        val seen = mutableListOf<ExecutorRequest>()
        val sent = mutableListOf<HttpRequestData>()
        var honouredYet = false
        val (client, inner) = wrappedClient(seen) { request ->
            sent += request
            if (!honouredYet) {
                honouredYet = true
                respond(boardJson, HttpStatusCode.OK, h(honoured))
            } else {
                throw java.io.IOException("connection reset")
            }
        }
        client.forAccount("1").boards.get("3")
        sent.clear()
        // An idempotent close and a read keep fizzy's rule: no resend after a network error.
        assertFailsWith<FizzyException.Network> { client.forAccount("1").cards.close(7) }
        assertEquals(1, sent.size, "a lost close is not resent")
        assertFailsWith<FizzyException.Network> { client.forAccount("1").boards.get("3") }
        assertEquals(2, sent.size, "a lost read is not resent")
        client.close()
        inner.close()
    }

    @Test
    fun noProbeWhileSupportIsKnown() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = client { request ->
            sent += request
            when (++n) {
                1 -> respond(boardJson, HttpStatusCode.OK, h())
                else -> throw java.io.IOException("connection reset")
            }
        }
        client.forAccount("1").boards.get("3")
        assertFailsWith<FizzyException.Network> { client.forAccount("1").cards.create(body) }
        assertEquals(2, sent.size)
        client.close()
    }

    @Test
    fun noProbeUnderAnAppExecutor() = runTest {
        val seen = mutableListOf<ExecutorRequest>()
        val client = FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { request ->
                seen += request
                throw java.io.IOException("connection reset")
            }
        }
        // The executor's own failure is passed through as the instance it threw
        // (README, "Request executor"), and no probe follows: its retries are its own.
        assertFailsWith<java.io.IOException> { client.forAccount("1").cards.create(body) }
        assertEquals(1, seen.size)
        assertTrue(v7Key.matches(seen[0].headers["Idempotency-Key"]!!))
        client.close()
    }

    // -- Refusals --

    @Test
    fun aRefusedMintedKeyIsResentOnceWithoutOne() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            respond(refusal("idempotency_unsupported"), HttpStatusCode.BadRequest, h(honoured))
        }
        // The keyless resend is refused too: it is never retried, and names no key.
        val e = assertFailsWith<FizzyException.Validation> { client.forAccount("1").cards.create(body) }
        assertEquals(2, sent.size)
        assertTrue(v7Key.matches(keyOf(sent[0])!!))
        assertNull(keyOf(sent[1]))
        assertNull(e.idempotencyKey)
        client.close()
    }

    @Test
    fun underAnAppExecutorAStatusAnswerCarriesTheKey() = runTest {
        var answer: ExecutorResponse = ExecutorResponse(500, h(), "{}".encodeToByteArray())
        val seen = mutableListOf<ExecutorRequest>()
        val client = FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { request ->
                seen += request
                answer
            }
        }
        val api = assertFailsWith<FizzyException.Api> { client.forAccount("1").cards.create(body) }
        assertEquals(seen.last().headers["Idempotency-Key"], api.idempotencyKey)

        answer = ExecutorResponse(409, h(honoured), refusal("idempotency_outcome_unknown").encodeToByteArray())
        val unknown = assertFailsWith<OutcomeUnknownException> { client.forAccount("1").cards.create(body) }
        assertEquals(seen.last().headers["Idempotency-Key"], unknown.idempotencyKey)
        assertEquals(409, unknown.httpStatus)
        assertEquals(2, seen.size)
        client.close()
    }

    @Test
    fun aRefusedCallersKeyFailsAsAny400() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            respond(refusal("idempotency_unsupported"), HttpStatusCode.BadRequest, h(honoured))
        }
        val e = assertFailsWith<FizzyException.Validation> {
            client.forAccount("1").cards.create(body, requestOptions = RequestOptions.Default.withHeader("idempotency-key", "\"mine\""))
        }
        assertEquals(1, sent.size)
        assertEquals("\"mine\"", e.idempotencyKey)
        client.close()
    }

    @Test
    fun underAnAppExecutorARefusedMintedKeyIsHandedOverAgainWithoutIt() = runTest {
        val seen = mutableListOf<ExecutorRequest>()
        val client = FizzyClient {
            accessToken("test-token")
            executor = RequestExecutor { request ->
                seen += request
                if (seen.size == 1) {
                    ExecutorResponse(400, h(), refusal("idempotency_unsupported").encodeToByteArray())
                } else {
                    ExecutorResponse(201, h(), cardJson().encodeToByteArray())
                }
            }
        }
        client.forAccount("1").cards.create(body)
        assertEquals(2, seen.size)
        assertTrue(v7Key.matches(seen[0].headers["Idempotency-Key"]!!))
        assertNull(seen[1].headers["Idempotency-Key"])
        client.close()
    }

    @Test
    fun outcomeUnknownRefusalsFailWithTheKey() = runTest {
        for ((status, code) in listOf(
            HttpStatusCode.Conflict to "idempotency_outcome_unknown",
            HttpStatusCode.Conflict to "idempotency_unreplayable",
            HttpStatusCode.Gone to "idempotency_key_expired",
        )) {
            var requests = 0
            val client = client { _ ->
                requests++
                respond(refusal(code), status, h(honoured, "X-Request-Id" to "req-1"))
            }
            val e = assertFailsWith<OutcomeUnknownException>(code) { client.forAccount("1").cards.create(body) }
            assertEquals(1, requests, code)
            assertTrue(v7Key.matches(e.idempotencyKey), e.idempotencyKey)
            assertEquals(status.value, e.httpStatus)
            assertEquals("outcome_unknown", e.code)
            assertEquals(false, e.retryable)
            assertEquals(7, e.exitCode)
            assertEquals("req-1", e.requestId)
            assertEquals("Idempotency refusal", e.message)
            client.close()
        }
    }

    @Test
    fun aRefusalCodeOnAnotherStatusOrAnUnkeyedRequestMapsAsItsStatus() = runTest {
        val client = client { _ -> respond(refusal("idempotency_key_expired"), HttpStatusCode.Conflict, h()) }
        val keyed = assertFailsWith<FizzyException.Api> { client.forAccount("1").cards.create(body) }
        assertEquals(409, keyed.httpStatus)
        assertTrue(keyed.idempotencyKey != null)
        // A PATCH carrying a caller's Idempotency-Key is no keyed create: no key on its error.
        val other = client { _ -> respond(refusal("idempotency_outcome_unknown"), HttpStatusCode.Conflict, h()) }
        val put = assertFailsWith<FizzyException.Api> {
            other.forAccount("1").boards.update(
                "3", UpdateBoardBody(name = "P"), requestOptions = RequestOptions.Default.withHeader("Idempotency-Key", "k"),
            )
        }
        assertNull(put.idempotencyKey)
        client.close()
        other.close()
    }

    @Test
    fun anHonouredOriginRetriesA409InProgressAndAPlain409IsFinal() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = client { request ->
            sent += request
            when (++n) {
                1 -> respond(boardJson, HttpStatusCode.OK, h(honoured))
                2 -> respond(refusal("idempotency_in_progress"), HttpStatusCode.Conflict, h(honoured, "Retry-After" to "1"))
                3 -> created()
                4 -> respond("""{"error":"Conflict"}""", HttpStatusCode.Conflict, h(honoured))
                else -> created()
            }
        }
        client.forAccount("1").boards.get("3")
        client.forAccount("1").cards.create(body)
        assertEquals(3, sent.size)
        assertEquals(keyOf(sent[1]), keyOf(sent[2]))
        val e = assertFailsWith<FizzyException.Api> { client.forAccount("1").cards.create(body) }
        assertEquals(4, sent.size, "a plain 409 is final")
        assertEquals(keyOf(sent[3]), e.idempotencyKey)
        client.close()
    }

    @Test
    fun anExhausted409InProgressSurfacesAsA409CarryingTheKey() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            if (request.method == HttpMethod.Get) {
                respond(boardJson, HttpStatusCode.OK, h(honoured))
            } else {
                respond(refusal("idempotency_in_progress"), HttpStatusCode.Conflict, h(honoured))
            }
        }
        client.forAccount("1").boards.get("3")
        val e = assertFailsWith<FizzyException.Api> { client.forAccount("1").cards.create(body) }
        assertEquals(409, e.httpStatus)
        assertTrue(sent.size > 2, "retried")
        assertEquals(1, sent.drop(1).map { keyOf(it) }.toSet().size)
        assertEquals(keyOf(sent[1]), e.idempotencyKey)
        // The body the loop read for its code is still the error's message.
        assertEquals("Idempotency refusal", e.message)
        client.close()
    }

    @Test
    fun aStoredAnswerWithdrawsNoSupport() = runTest {
        // With the ETag store: a wire 304 without the header is not a 2xx, and
        // the stored 200 it answers with is not a response the server sent.
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = FizzyClient {
            accessToken("test-token")
            enableCache = true
            engine = MockEngine { request ->
                sent += request
                when (++n) {
                    1 -> respond(boardJson, HttpStatusCode.OK, h(honoured, "ETag" to "\"v3\""))
                    2 -> respond("", HttpStatusCode.NotModified, headersOf("ETag", "\"v3\""))
                    3 -> respond("unavailable", HttpStatusCode.ServiceUnavailable)
                    else -> created()
                }
            }
        }
        client.forAccount("1").boards.get("3")
        client.forAccount("1").boards.get("3")
        client.forAccount("1").cards.create(body)
        assertEquals(4, sent.size, "still honoured: the create retried its 503")
        client.close()
    }

    @Test
    fun aSessionCreateIsSentOnceWithNoProbe() = runTest {
        // The session operations declare one attempt: a lost sign-in is
        // neither probed for nor resent, even on an honoured origin.
        val sent = mutableListOf<HttpRequestData>()
        var n = 0
        val client = client { request ->
            sent += request
            when (++n) {
                1 -> respond(boardJson, HttpStatusCode.OK, h(honoured))
                else -> throw java.io.IOException("connection reset")
            }
        }
        client.forAccount("1").boards.get("3")
        val e = assertFailsWith<FizzyException.Network> {
            client.forAccount("0").sessions.create(com.basecamp.fizzy.generated.services.CreateSessionBody(emailAddress = "a@example.com"))
        }
        assertEquals(listOf(HttpMethod.Get, HttpMethod.Post), sent.map { it.method })
        assertEquals(keyOf(sent[1]), e.idempotencyKey)
        assertEquals(false, e.retryable)

        val unknown = mutableListOf<HttpRequestData>()
        val fresh = client { request ->
            unknown += request
            throw java.io.IOException("connection reset")
        }
        assertFailsWith<FizzyException.Network> {
            fresh.forAccount("0").sessions.create(com.basecamp.fizzy.generated.services.CreateSessionBody(emailAddress = "a@example.com"))
        }
        assertEquals(listOf(HttpMethod.Post), unknown.map { it.method }, "support unknown, yet no probe: no resend could follow")
        client.close()
        fresh.close()
    }

    // -- Against today's server --

    @Test
    fun againstAServerSendingNoneOfTheHeadersOnlyTheMintedKeyAndOneProbeAreNew() = runTest {
        // A server that sends no Fresh-After, no Freshness and no
        // Idempotency-Key-Honored. While support is unknown, a lost create
        // gets one bare probe and no resend; the probe's 2xx without the
        // header settles support, so the next lost create gets none. Reads
        // and idempotent writes go out as they did, a create adds only its
        // key, and a 503 is final.
        val sent = mutableListOf<HttpRequestData>()
        var lose = true
        val client = client { request ->
            sent += request
            when {
                request.method == HttpMethod.Get && request.url.encodedPath == "/my/identity.json" ->
                    respond(personJson, HttpStatusCode.OK, h())
                request.method == HttpMethod.Get -> respond(boardJson, HttpStatusCode.OK, h())
                request.url.encodedPath.endsWith("/closure.json") -> respond("", HttpStatusCode.NoContent)
                lose -> throw java.io.IOException("connection reset")
                else -> respond("unavailable", HttpStatusCode.ServiceUnavailable)
            }
        }
        val account = client.forAccount("1")
        val first = assertFailsWith<FizzyException.Network> { account.cards.create(body) }
        assertEquals(listOf(HttpMethod.Post, HttpMethod.Get), sent.map { it.method }, "one probe, no resend")
        assertNull(keyOf(sent[1]))
        assertNull(sent[1].headers["Fresh-After"])
        assertEquals(keyOf(sent[0]), first.idempotencyKey)
        assertEquals(false, first.retryable)
        assertFailsWith<FizzyException.Network> { account.cards.create(body) }
        assertEquals(listOf(HttpMethod.Post), sent.drop(2).map { it.method }, "support is known: no second probe")

        lose = false
        val mark = sent.size
        account.boards.get("3")
        account.cards.close(7)
        assertFailsWith<FizzyException.Api> { account.cards.create(body) }
        val later = sent.drop(mark)
        assertEquals(3, later.size, "the create's 503 is final")
        for (request in sent) {
            assertNull(request.headers["Fresh-After"], "${request.method.value} ${request.url.encodedPath}")
        }
        assertNull(later[0].headers[HttpHeaders.CacheControl], "a read adds no Cache-Control")
        assertEquals(listOf(null, null), later.take(2).map { keyOf(it) })
        assertTrue(v7Key.matches(keyOf(later[2])!!))
        client.close()
    }

    // -- A caller's key --

    @Test
    fun aCallersKeyIsSentAsGivenAndNotMinted() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client { request ->
            sent += request
            created()
        }
        // Quoted or bare, a caller's key is neither quoted nor unquoted.
        val keys = listOf("\"order-42\"", "0b6c8a1e-8a3f-4a59-9a43-2f1c2a9d1b7e", "k".repeat(257))
        for (key in keys) {
            client.forAccount("1").cards.create(body, requestOptions = RequestOptions(headers = mapOf("Idempotency-Key" to key)))
        }
        assertEquals(keys.map { listOf(it) }, sent.map { it.headers.getAll("Idempotency-Key") })
        client.close()
    }

    @Test
    fun aCallersKeyNoHeaderCanCarryIsRefusedBeforeSending() = runTest {
        var requests = 0
        val client = client { _ ->
            requests++
            created()
        }
        for (bad in listOf("", "k".repeat(258), "café", "a\tb")) {
            assertFailsWith<FizzyException.Usage>(bad) {
                client.forAccount("1").cards.create(body, requestOptions = RequestOptions(headers = mapOf("Idempotency-Key" to bad)))
            }
        }
        assertEquals(0, requests)
        client.close()
    }

    private fun currentWallMillis(): Long = com.basecamp.fizzy.http.currentTimeMillis()
}
