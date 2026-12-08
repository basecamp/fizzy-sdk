package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.services.CreateBoardBody
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.engine.mock.respond
import io.ktor.client.plugins.HttpResponseValidator
import io.ktor.client.plugins.ResponseException
import io.ktor.client.plugins.api.createClientPlugin
import io.ktor.client.request.HttpRequestBuilder
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.client.request.header
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.encodedPath
import io.ktor.http.headersOf
import io.ktor.util.AttributeKey
import io.ktor.utils.io.ByteChannel
import io.ktor.utils.io.cancel
import kotlinx.io.IOException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.test.runTest
import kotlin.coroutines.cancellation.CancellationException
import kotlin.test.assertIs
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFails
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The SDK-owned cache policy (basecamp-sdk SPEC.md §13 "Cache Policy and
 * Reactive Reads") and the ETag store it drives (SPEC §17), ported from
 * basecamp-sdk's Kotlin ExecutorTest and PageReadRequestOptionsTest and, for
 * the store, which basecamp-sdk's Kotlin SDK does not have, from its Go
 * etag_store_test.go and TypeScript cache tests, onto Fizzy's boards.
 */
class CachePolicyTest {

    private val base = "https://fizzy.do"

    private fun board(id: Int, name: String = "Board $id") =
        """{"id":"$id","name":"$name","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"$base/999/boards/$id"}"""

    private val cacheOnly = RequestOptions.with(CachePolicy.Key, CachePolicy.CacheOnly)
    private val networkOnly = RequestOptions.with(CachePolicy.Key, CachePolicy.NetworkOnly)

    /** Every request the engine saw, and what an app plugin read under [CachePolicy.Key]. */
    private class Seen {
        val requests = mutableListOf<HttpRequestData>()
        val policies = mutableListOf<CachePolicy?>()
    }

    private fun MockRequestHandleScope.ok(body: String, vararg headers: Pair<String, String>): HttpResponseData =
        respond(body, HttpStatusCode.OK, headersOf(*(listOf(HttpHeaders.ContentType to "application/json") + headers)
            .map { it.first to listOf(it.second) }.toTypedArray()))

    private fun MockRequestHandleScope.status(code: Int, vararg headers: Pair<String, String>): HttpResponseData =
        respond("", HttpStatusCode.fromValue(code), headersOf(*headers.map { it.first to listOf(it.second) }.toTypedArray()))

    /** A client over [answer]; [store] turns on the SDK's ETag store. */
    private fun client(
        seen: Seen,
        store: Boolean = false,
        auth: AuthStrategy = BearerAuth(StaticTokenProvider("token-a")),
        answer: MockRequestHandleScope.(HttpRequestData) -> HttpResponseData,
    ): FizzyClient {
        val engine = MockEngine { request ->
            seen.requests += request
            answer(request)
        }
        // An app's plugin, reading the key where an app's transport would.
        val http = HttpClient(engine) {
            install(createClientPlugin("PolicyProbe") {
                onRequest { request, _ -> seen.policies += request.attributes.getOrNull(CachePolicy.Key) }
            })
        }
        return FizzyClient(auth, FizzyConfig(baseUrl = base, enableCache = store), NoopHooks, null, http)
    }

    // -- The key and its values --

    @Test
    fun theKeyIsSetAsTheSpecSpellsIt() {
        val options = RequestOptions.with(CachePolicy.Key, CachePolicy.CacheOnly)
        assertEquals(CachePolicy.CacheOnly, options[CachePolicy.Key])
        assertEquals(CachePolicy.CacheOnly, options.cachePolicy)
        assertEquals(CachePolicy.Default, RequestOptions.Default.cachePolicy)
        assertEquals(listOf("Default", "CacheOnly", "NetworkOnly"), CachePolicy.entries.map { it.name })
    }

    @Test
    fun aValueThatIsNotAPolicyIsDefault() = runTest {
        val seen = Seen()
        @Suppress("UNCHECKED_CAST")
        val bogus = RequestOptions.with(CachePolicy.Key as AttributeKey<Any>, "cache-only")
        client(seen) { ok("[${board(1)}]") }.forAccount("999").boards.list(requestOptions = bogus)
        assertNull(seen.requests.single().headers[HttpHeaders.CacheControl])
    }

    // -- No SDK store: the policy in HTTP's terms --

    @Test
    fun withoutAStoreAGetCarriesThePolicysDirective() = runTest {
        val seen = Seen()
        val account = client(seen) { ok("[${board(1)}]") }.forAccount("999")
        account.boards.list(requestOptions = cacheOnly)
        account.boards.list(requestOptions = networkOnly)
        account.boards.list(requestOptions = RequestOptions.with(CachePolicy.Key, CachePolicy.Default))
        account.boards.list()

        assertEquals(
            listOf("only-if-cached", "no-cache", null, null),
            seen.requests.map { it.headers[HttpHeaders.CacheControl] },
        )
        // The transport sees the key with the rest of the options.
        assertEquals(listOf(CachePolicy.CacheOnly, CachePolicy.NetworkOnly, CachePolicy.Default, null), seen.policies)
    }

    @Test
    fun aCallerCacheControlReplacesThePolicysDirective() = runTest {
        val seen = Seen()
        client(seen) { ok("[${board(1)}]") }.forAccount("999").boards
            .list(requestOptions = cacheOnly.withHeader("Cache-Control", "max-age=0"))
        assertEquals(listOf("max-age=0"), seen.requests.single().headers.getAll(HttpHeaders.CacheControl))
    }

    @Test
    fun aWriteUnderCacheOnlyIsSentWithoutADirectiveAndItsTransportSeesDefault() = runTest {
        val seen = Seen()
        client(seen) { respond(board(1), HttpStatusCode.Created, headersOf(HttpHeaders.ContentType, "application/json")) }
            .forAccount("999").boards.create(CreateBoardBody(name = "B"), requestOptions = cacheOnly)
        val r = seen.requests.single()
        assertEquals(HttpMethod.Post, r.method)
        assertNull(r.headers[HttpHeaders.CacheControl])
        assertEquals(listOf<CachePolicy?>(CachePolicy.Default), seen.policies)
    }

    @Test
    fun withoutAStoreAnOnlyIfCached504IsCacheMissSentOnce() = runTest {
        val seen = Seen()
        val e = assertFailsWith<FizzyException.CacheMiss> {
            client(seen) { status(504) }.forAccount("999").boards.list(requestOptions = cacheOnly)
        }
        assertEquals(1, seen.requests.size)
        assertFalse(e.retryable)
    }

    @Test
    fun everyPageOfAWalkAndAPageReadCarriesThePolicy() = runTest {
        val seen = Seen()
        val account = client(seen) { request ->
            if ("page=2" in request.url.toString()) ok("[${board(2)}]")
            else ok("[${board(1)}]", HttpHeaders.Link to "</999/boards.json?page=2>; rel=\"next\"")
        }.forAccount("999")

        assertEquals(2, account.boards.list(requestOptions = networkOnly).size)
        val first = account.boards.listPage(requestOptions = networkOnly)
        account.boards.listPage(first.next, requestOptions = networkOnly)

        assertEquals(4, seen.requests.size)
        assertTrue(seen.requests.all { it.headers[HttpHeaders.CacheControl] == "no-cache" })
        assertTrue(seen.policies.all { it == CachePolicy.NetworkOnly })
    }

    // -- Under an app executor --

    private class Recording(val answer: (ExecutorRequest) -> ExecutorResponse) : RequestExecutor {
        val requests = mutableListOf<ExecutorRequest>()
        override suspend fun execute(request: ExecutorRequest): ExecutorResponse {
            requests += request
            return answer(request)
        }
    }

    private fun json(code: Int, body: String) =
        ExecutorResponse(code, headersOf(HttpHeaders.ContentType, "application/json"), body.encodeToByteArray())

    @Test
    fun underAnExecutorThePolicyRidesTheOptionsAndTheHeader() = runTest {
        val ex = Recording { json(200, "[${board(1)}]") }
        val account = FizzyClient { baseUrl = base; executor = ex }.forAccount("999")
        account.boards.list(requestOptions = cacheOnly)
        account.boards.list(requestOptions = networkOnly)
        account.boards.list()

        assertEquals("only-if-cached", ex.requests[0].headers[HttpHeaders.CacheControl])
        assertEquals(CachePolicy.CacheOnly, ex.requests[0].requestOptions[CachePolicy.Key])
        assertEquals("no-cache", ex.requests[1].headers[HttpHeaders.CacheControl])
        assertEquals(CachePolicy.NetworkOnly, ex.requests[1].requestOptions[CachePolicy.Key])
        assertNull(ex.requests[2].headers[HttpHeaders.CacheControl])
    }

    @Test
    fun aNonGetNeverCarriesACachePolicyToTheExecutor() = runTest {
        val ex = Recording { json(201, board(1)) }
        val options = cacheOnly.withHeader("X-Request-Tag", "t")
        FizzyClient { baseUrl = base; executor = ex }.forAccount("999").boards
            .create(CreateBoardBody(name = "B"), requestOptions = options)

        val sent = ex.requests.single()
        assertEquals(CachePolicy.Default, sent.requestOptions[CachePolicy.Key])
        assertEquals("t", sent.headers["X-Request-Tag"])
        assertNull(sent.headers[HttpHeaders.CacheControl])
    }

    @Test
    fun underAnExecutorACallerCacheControlReplacesThePolicys() = runTest {
        val ex = Recording { json(200, "[${board(1)}]") }
        FizzyClient { baseUrl = base; executor = ex }.forAccount("999").boards
            .list(requestOptions = networkOnly.withHeader("Cache-Control", "max-age=600"))
        val sent = ex.requests.single()
        assertEquals(listOf("max-age=600"), sent.headers.getAll(HttpHeaders.CacheControl))
        assertEquals(CachePolicy.NetworkOnly, sent.requestOptions[CachePolicy.Key])
    }

    @Test
    fun aPageReadUnderAnExecutorCarriesThePolicy() = runTest {
        val ex = Recording { json(200, "[${board(1)}]") }
        FizzyClient { baseUrl = base; executor = ex }.forAccount("999").boards
            .listPage("$base/999/boards.json?page=2", requestOptions = cacheOnly)
        val sent = ex.requests.single()
        assertEquals(CachePolicy.CacheOnly, sent.requestOptions[CachePolicy.Key])
        assertEquals("only-if-cached", sent.headers[HttpHeaders.CacheControl])
    }

    // -- With the SDK store --

    @Test
    fun defaultRevalidatesAndA304IsAnsweredFromTheStore() = runTest {
        val seen = Seen()
        val account = client(seen, store = true) { request ->
            if (request.headers[HttpHeaders.IfNoneMatch] == "\"v1\"") status(304, HttpHeaders.ETag to "\"v1\"")
            else ok("[${board(1, "Stored")}]", HttpHeaders.ETag to "\"v1\"")
        }.forAccount("999")

        assertEquals("Stored", account.boards.list().single().name)
        assertEquals("Stored", account.boards.list().single().name)

        assertEquals(listOf(null, "\"v1\""), seen.requests.map { it.headers[HttpHeaders.IfNoneMatch] })
        assertNull(seen.requests[1].headers[HttpHeaders.CacheControl], "default sends no directive")
    }

    @Test
    fun cacheOnlyIsAnsweredFromTheStoreAndSendsNothing() = runTest {
        val seen = Seen()
        val account = client(seen, store = true) { ok("[${board(1, "Stored")}]", HttpHeaders.ETag to "\"v1\"") }.forAccount("999")
        account.boards.list()

        assertEquals("Stored", account.boards.list(requestOptions = cacheOnly).single().name)
        assertEquals(1, seen.requests.size, "a cache-only hit sends nothing")
    }

    @Test
    fun cacheOnlyWithNothingStoredIsCacheMissUnsent() = runTest {
        val seen = Seen()
        val account = client(seen, store = true) { ok("[${board(1)}]", HttpHeaders.ETag to "\"v1\"") }.forAccount("999")
        val e = assertFailsWith<FizzyException.CacheMiss> { account.boards.list(requestOptions = cacheOnly) }
        assertEquals(0, seen.requests.size)
        assertFalse(e.retryable)
        assertNull(e.httpStatus)
    }

    @Test
    fun networkOnlyGoesToTheOriginAndStoresWhatComesBack() = runTest {
        val seen = Seen()
        var version = 1
        val account = client(seen, store = true) { request ->
            if (request.headers[HttpHeaders.IfNoneMatch] == "\"v$version\"") status(304)
            else ok("[${board(1, "v$version")}]", HttpHeaders.ETag to "\"v$version\"")
        }.forAccount("999")

        account.boards.list()
        // A 304 confirms the stored entry.
        assertEquals("v1", account.boards.list(requestOptions = networkOnly).single().name)
        assertEquals("no-cache", seen.requests[1].headers[HttpHeaders.CacheControl])
        assertEquals("\"v1\"", seen.requests[1].headers[HttpHeaders.IfNoneMatch])

        version = 2
        assertEquals("v2", account.boards.list(requestOptions = networkOnly).single().name)
        assertEquals("v2", account.boards.list(requestOptions = cacheOnly).single().name, "the fresh answer was stored")
        assertEquals(3, seen.requests.size)
    }

    // -- Store keying: the URL and every credential --

    /** An auth strategy whose identity the test switches: a bearer token, a cookie session, or a custom header. */
    private class Switching(var set: HttpRequestBuilder.() -> Unit) : AuthStrategy {
        override suspend fun authenticate(request: HttpRequestBuilder) = request.set()
    }

    @Test
    fun twoIdentitiesNeverShareAnEntry() = runTest {
        val seen = Seen()
        val auth = Switching { header(HttpHeaders.Authorization, "Bearer a") }
        val account = client(seen, store = true, auth = auth) {
            ok("[${board(1, "for a")}]", HttpHeaders.ETag to "\"v1\"")
        }.forAccount("999")
        account.boards.list()
        assertEquals("for a", account.boards.list(requestOptions = cacheOnly).single().name)

        val others = listOf<HttpRequestBuilder.() -> Unit>(
            { header(HttpHeaders.Authorization, "Bearer b") },
            { header(HttpHeaders.Cookie, "session_token=a") },
            { header("X-Api-Key", "a") },
            { header(HttpHeaders.Authorization, "Bearer a"); header("X-Api-Key", "a") },
        )
        for (other in others) {
            auth.set = other
            assertFailsWith<FizzyException.CacheMiss> { account.boards.list(requestOptions = cacheOnly) }
        }
        // And none of them was sent the first identity's validator.
        auth.set = { header(HttpHeaders.Cookie, "session_token=a") }
        account.boards.list()
        assertNull(seen.requests.last().headers[HttpHeaders.IfNoneMatch])

        auth.set = { header(HttpHeaders.Authorization, "Bearer a") }
        assertEquals("for a", account.boards.list(requestOptions = cacheOnly).single().name)
    }

    @Test
    fun theUrlIsPartOfTheKey() = runTest {
        val seen = Seen()
        val account = client(seen, store = true) { ok(board(1), HttpHeaders.ETag to "\"v1\"") }.forAccount("999")
        account.boards.get("1")
        assertEquals("1", account.boards.get("1", requestOptions = cacheOnly).id)
        assertFailsWith<FizzyException.CacheMiss> { account.boards.get("2", requestOptions = cacheOnly) }
    }

    // -- The store steps aside for caller headers and configure --

    @Test
    fun aCallerHeaderOrConfigureTurnsTheStoreAside() = runTest {
        val seen = Seen()
        var name = "first"
        val account = client(seen, store = true) { ok("[${board(1, name)}]", HttpHeaders.ETag to "\"v-$name\"") }
            .forAccount("999")
        account.boards.list()

        name = "aside"
        val asides = listOf(
            RequestOptions.Default.withHeader("X-Request-Tag", "t"),
            RequestOptions.Default.withHeader("If-None-Match", "\"mine\""),
            RequestOptions.Default.withConfigure { },
        )
        for (aside in asides) {
            account.boards.list(requestOptions = aside)
            val sent = seen.requests.last()
            // No validator of the store's: a caller's own is its own.
            assertTrue(sent.headers.getAll(HttpHeaders.IfNoneMatch).orEmpty().none { it == "\"v-first\"" })
            // Under cache-only nothing local can answer it: a miss, unsent.
            val before = seen.requests.size
            assertFailsWith<FizzyException.CacheMiss> {
                account.boards.list(requestOptions = aside.with(CachePolicy.Key, CachePolicy.CacheOnly))
            }
            assertEquals(before, seen.requests.size)
        }
        // Nothing the asides got was stored.
        assertEquals("first", account.boards.list(requestOptions = cacheOnly).single().name)
    }

    // -- Removal on 401, 403, 404, 410 --

    @Test
    fun anEntryIsRemovedOn401403404And410() = runTest {
        for (code in listOf(401, 403, 404, 410)) {
            val seen = Seen()
            var gone = false
            val account = client(seen, store = true) {
                if (gone) status(code) else ok(board(1), HttpHeaders.ETag to "\"v1\"")
            }.forAccount("999")
            account.boards.get("1")
            gone = true
            assertFailsWith<FizzyException> { account.boards.get("1") }
            assertFailsWith<FizzyException.CacheMiss>("after $code") { account.boards.get("1", requestOptions = cacheOnly) }
        }
    }

    @Test
    fun anEntryIsRemovedOn401403404And410WhoseBodyFailsToArrive() = runTest {
        // The SDK's own Ktor client. An app's client whose validator reads the
        // body first (expectSuccess = true does) fails on that read, before the
        // SDK sees the status: that entry stays, a boundary the PR names.
        for (code in listOf(401, 403, 404, 410)) {
            val seen = Seen()
            var gone = false
            val engine = MockEngine { request ->
                seen.requests += request
                if (gone) {
                    // The status and headers arrive; the body stream then fails.
                    val cut = ByteChannel(autoFlush = true).apply { cancel(IOException("connection reset")) }
                    respond(cut, HttpStatusCode.fromValue(code), headersOf(HttpHeaders.ContentType, "application/json"))
                } else {
                    respond(board(1), HttpStatusCode.OK, headersOf(HttpHeaders.ContentType to listOf("application/json"), HttpHeaders.ETag to listOf("\"v1\"")))
                }
            }
            val config = FizzyConfig(baseUrl = base, enableCache = true, enableRetry = false)
            val auth = BearerAuth(StaticTokenProvider("token-a"))
            val account = FizzyClient(auth, config, NoopHooks, engine, null).forAccount("999")
            account.boards.get("1")
            assertEquals("1", account.boards.get("1", requestOptions = cacheOnly).id)
            gone = true
            assertFails { account.boards.get("1") }
            val sent = seen.requests.size
            assertFailsWith<FizzyException.CacheMiss>("after $code") {
                account.boards.get("1", requestOptions = cacheOnly)
            }
            assertEquals(sent, seen.requests.size)
        }
    }

    @Test
    fun anAppClientThatExpectsSuccessKeepsItsHandlerAndStillEvicts() = runTest {
        // The SDK leaves an app's expectSuccess alone: its validator throws a
        // ResponseException, its handler sees it, and the SDK classifies the
        // response that exception carries, evicting on 401, 403, 404 and 410.
        for (code in listOf(401, 403, 404, 410)) {
            val seen = Seen()
            var gone = false
            val handled = mutableListOf<Int>()
            val http = HttpClient(MockEngine { request ->
                seen.requests += request
                if (gone) respond("{}", HttpStatusCode.fromValue(code), headersOf(HttpHeaders.ContentType, "application/json"))
                else respond(board(1), HttpStatusCode.OK, headersOf(HttpHeaders.ContentType to listOf("application/json"), HttpHeaders.ETag to listOf("\"v1\"")))
            }) {
                expectSuccess = true
                HttpResponseValidator {
                    handleResponseExceptionWithRequest { e, _ -> if (e is ResponseException) handled += e.response.status.value }
                }
            }
            val account = FizzyClient(
                BearerAuth(StaticTokenProvider("token-a")),
                FizzyConfig(baseUrl = base, enableCache = true, enableRetry = false),
                NoopHooks, null, http,
            ).forAccount("999")
            account.boards.get("1")
            assertEquals("1", account.boards.get("1", requestOptions = cacheOnly).id)
            gone = true
            assertFailsWith<FizzyException>("after $code") { account.boards.get("1") }
            assertEquals(listOf(code), handled, "the app's handler, after $code")
            val sent = seen.requests.size
            assertFailsWith<FizzyException.CacheMiss>("after $code") { account.boards.get("1", requestOptions = cacheOnly) }
            assertEquals(sent, seen.requests.size)
        }
    }

    @Test
    fun anEntrySurvivesA500() = runTest {
        val seen = Seen()
        var failing = false
        val account = FizzyClient(
            BearerAuth(StaticTokenProvider("token-a")),
            FizzyConfig(baseUrl = base, enableCache = true, enableRetry = false),
            NoopHooks,
            MockEngine { request ->
                seen.requests += request
                if (failing) respond("", HttpStatusCode.InternalServerError)
                else respond(board(1), HttpStatusCode.OK, headersOf(HttpHeaders.ContentType to listOf("application/json"), HttpHeaders.ETag to listOf("\"v1\"")))
            },
            null,
        ).forAccount("999")
        account.boards.get("1")
        failing = true
        assertFailsWith<FizzyException> { account.boards.get("1") }
        assertEquals("1", account.boards.get("1", requestOptions = cacheOnly).id)
    }

    // -- The request hooks report what the caller receives --

    @Test
    fun aRevalidated304ReachesTheEndHookAsTheStored200FromCache() = runTest {
        val starts = mutableListOf<Int>()
        val ends = mutableListOf<Pair<Int, Boolean>>()
        val hooks = object : FizzyHooks {
            override fun onRequestStart(info: RequestInfo) { starts += info.attempt }
            override fun onRequestEnd(info: RequestInfo, result: RequestResult) { ends += result.statusCode to result.fromCache }
        }
        val engine = MockEngine { request ->
            if (request.headers[HttpHeaders.IfNoneMatch] == "\"v1\"") status(304, HttpHeaders.ETag to "\"v1\"")
            else ok("[${board(1, "Stored")}]", HttpHeaders.ETag to "\"v1\"")
        }
        val account = FizzyClient(BearerAuth(StaticTokenProvider("token-a")), FizzyConfig(baseUrl = base, enableCache = true), hooks, null, HttpClient(engine))
            .forAccount("999")
        account.boards.list()

        assertEquals("Stored", account.boards.list().single().name)
        assertEquals(listOf(200 to false, 200 to true), ends)
        assertEquals(2, starts.size, "one end per start")
    }

    // -- A cancelled caller gets its cancellation, not a local answer --

    /** What [read] ended in, run in a scope cancelled before it starts. */
    private suspend fun <T> outcomeOnceCancelled(read: suspend () -> T): Result<T> {
        var outcome: Result<T>? = null
        runCatching { coroutineScope { cancel(); outcome = runCatching { read() } } }
        return checkNotNull(outcome)
    }

    @Test
    fun aCancelledCacheOnlyReadIsCancelledNotAnsweredOrAMiss() = runTest {
        val seen = Seen()
        val account = client(seen, store = true) { request ->
            if ("page=2" in request.url.toString()) ok("[${board(2)}]", HttpHeaders.ETag to "\"p2\"")
            else ok("[${board(1)}]", HttpHeaders.ETag to "\"p1\"", HttpHeaders.Link to "</999/boards.json?page=2>; rel=\"next\"")
        }.forAccount("999")
        account.boards.list()
        val page = account.boards.listPage(requestOptions = cacheOnly)

        assertIs<CancellationException>(outcomeOnceCancelled { account.boards.list(requestOptions = cacheOnly) }.exceptionOrNull(), "hit")
        assertIs<CancellationException>(outcomeOnceCancelled { account.boards.listPage(page.next, requestOptions = cacheOnly) }.exceptionOrNull(), "walk page")
        assertIs<CancellationException>(outcomeOnceCancelled { account.boards.get("7", requestOptions = cacheOnly) }.exceptionOrNull(), "miss")
        assertIs<CancellationException>(
            outcomeOnceCancelled { account.boards.list(requestOptions = cacheOnly.withHeader("X-Request-Tag", "t")) }.exceptionOrNull(),
            "step-aside miss",
        )
        assertEquals(2, seen.requests.size, "nothing sent")
    }

    @Test
    fun aCancelledWalksFollowUpPageAnsweredLocallyIsCancelled() = runTest {
        // An entry point's withContext checks cancellation on entry; a walk's
        // follow-up pages call the transport directly (BaseService.fetchPage),
        // as here, with nothing between them that checks it.
        val seen = Seen()
        val fizzy = client(seen, store = true) { ok("[${board(2)}]", HttpHeaders.ETag to "\"p2\"") }
        val next = "$base/999/boards.json?page=2"
        fizzy.forAccount("999").boards.listPage(next)

        val hit = outcomeOnceCancelled { fizzy.httpClient.requestWithRetry(HttpMethod.Get, next, requestOptions = cacheOnly) }
        assertIs<CancellationException>(hit.exceptionOrNull(), "hit")
        val miss = outcomeOnceCancelled {
            fizzy.httpClient.requestWithRetry(HttpMethod.Get, "$base/999/boards.json?page=3", requestOptions = cacheOnly)
        }
        assertIs<CancellationException>(miss.exceptionOrNull(), "miss")
        assertEquals(1, seen.requests.size, "nothing sent")
    }

    // -- Link, X-Total-Count and the final URL go with the entry --

    @Test
    fun aWalkAnsweredFromTheStoreWalksItsStoredPages() = runTest {
        val seen = Seen()
        val account = client(seen, store = true) { request ->
            if ("page=2" in request.url.toString()) ok("[${board(2)}]", HttpHeaders.ETag to "\"p2\"")
            else ok("[${board(1)}]", HttpHeaders.ETag to "\"p1\"", HttpHeaders.Link to "</999/boards.json?page=2>; rel=\"next\"", "X-Total-Count" to "2")
        }.forAccount("999")
        assertEquals(listOf("1", "2"), account.boards.list().map { it.id })

        assertEquals(listOf("1", "2"), account.boards.list(requestOptions = cacheOnly).map { it.id })
        val page = account.boards.listPage(requestOptions = cacheOnly)
        assertEquals("$base/999/boards.json?page=2", page.next)
        assertEquals(2L, page.totalCount)
        assertEquals("2", account.boards.listPage(page.next, requestOptions = cacheOnly).single().id)
        assertEquals(2, seen.requests.size, "the cache-only reads sent nothing")
    }

    @Test
    fun a304RestoresTheEntrysLinkAndTotalCountAndItsOwnWin() = runTest {
        val seen = Seen()
        var revalidations = 0
        val account = client(seen, store = true) { request ->
            if (request.headers[HttpHeaders.IfNoneMatch] == "\"p1\"") {
                // The first 304 repeats nothing; the second sends its own total.
                if (revalidations++ == 0) status(304) else status(304, "X-Total-Count" to "7")
            } else {
                ok("[${board(1)}]", HttpHeaders.ETag to "\"p1\"", HttpHeaders.Link to "</999/boards.json?page=2>; rel=\"next\"", "X-Total-Count" to "2")
            }
        }.forAccount("999")
        account.boards.listPage()

        val restored = account.boards.listPage()
        assertEquals("$base/999/boards.json?page=2", restored.next)
        assertEquals(2L, restored.totalCount)

        val own = account.boards.listPage()
        assertEquals(7L, own.totalCount)
        assertEquals("$base/999/boards.json?page=2", own.next)
        // The 304's total was stored back with the entry.
        assertEquals(7L, account.boards.listPage(requestOptions = cacheOnly).totalCount)
    }

    @Test
    fun aRedirectedResponseIsNeverStoredOrAnsweredFromTheStore() = runTest {
        val seen = Seen()
        var moved = false
        val account = client(seen, store = true) { request ->
            when {
                request.url.encodedPath == "/999/boards.json" && moved -> status(302, HttpHeaders.Location to "$base/999/moved/boards.json")
                else -> ok("[${board(1)}]", HttpHeaders.ETag to "\"p1\"", HttpHeaders.Link to "<boards.json?page=2>; rel=\"next\"")
            }
        }.forAccount("999")
        account.boards.listPage()
        assertEquals(1, account.boards.listPage(requestOptions = cacheOnly).items.size, "the direct answer was stored")

        moved = true
        val network = account.boards.listPage()
        assertEquals("$base/999/moved/boards.json?page=2", network.next)
        // The redirect target's answer, authenticated afresh on its own hop, was
        // not stored under the first hop's key, and the URL's old entry is gone.
        assertFailsWith<FizzyException.CacheMiss> { account.boards.listPage(requestOptions = cacheOnly) }
    }

    @Test
    fun aRedirectChainBackToTheRequestedUrlStaysRedirected() = runTest {
        val seen = Seen()
        var chain = false
        var hitsOnA = 0
        val account = client(seen, store = true) { request ->
            val onA = request.url.encodedPath == "/999/boards.json"
            when {
                // A -> B -> A: the chain's last hop is the requested URL itself.
                chain && onA && hitsOnA++ == 0 -> status(302, HttpHeaders.Location to "$base/999/elsewhere.json")
                chain && !onA -> status(302, HttpHeaders.Location to "$base/999/boards.json")
                chain && request.headers[HttpHeaders.IfNoneMatch] == "\"p1\"" -> status(304)
                else -> ok("[${board(1, if (chain) "after" else "before")}]", HttpHeaders.ETag to "\"p${if (chain) 2 else 1}\"")
            }
        }.forAccount("999")
        account.boards.listPage()

        chain = true
        // Not answered from the store through the chain: the last hop sent no
        // validator, though it is the requested URL, and got the fresh body.
        assertEquals("after", account.boards.listPage().items.single().name)
        assertEquals("$base/999/boards.json", seen.requests.last().url.toString())
        assertNull(seen.requests.last().headers[HttpHeaders.IfNoneMatch])
        // Nor was the chain's answer stored.
        assertFailsWith<FizzyException.CacheMiss> { account.boards.listPage(requestOptions = cacheOnly) }
    }

    /** A client whose app plugin moves each request to another URL while [moving] says so. */
    private fun movingClient(seen: Seen, moving: () -> Boolean, answer: MockRequestHandleScope.(HttpRequestData) -> HttpResponseData): FizzyClient {
        val http = HttpClient(MockEngine { request -> seen.requests += request; answer(request) }) {
            install(createClientPlugin("Mover") {
                onRequest { request, _ -> if (moving()) request.url.encodedPath = "/999/elsewhere.json" }
            })
        }
        return FizzyClient(BearerAuth(StaticTokenProvider("token-a")), FizzyConfig(baseUrl = base, enableCache = true), NoopHooks, null, http)
    }

    @Test
    fun anAnswerFromAnotherUrlThanRequestedIsNeverStored() = runTest {
        val seen = Seen()
        val account = movingClient(seen, { true }) { ok("[${board(1, "target")}]", HttpHeaders.ETag to "\"t\"") }.forAccount("999")
        assertEquals("target", account.boards.list().single().name)
        val before = seen.requests.size
        assertFailsWith<FizzyException.CacheMiss> { account.boards.list(requestOptions = cacheOnly) }
        assertEquals(before, seen.requests.size)
    }

    @Test
    fun a304FromAnotherUrlThanRequestedDoesNotReplayTheStoredBody() = runTest {
        val seen = Seen()
        var moving = false
        val account = movingClient(seen, { moving }) { request ->
            if (request.headers[HttpHeaders.IfNoneMatch] == "\"p1\"") status(304)
            else ok("[${board(1, "source")}]", HttpHeaders.ETag to "\"p1\"")
        }.forAccount("999")
        account.boards.list()

        moving = true
        assertFailsWith<FizzyException> { account.boards.list() }
        assertEquals("/999/elsewhere.json", seen.requests.last().url.encodedPath)
        assertFailsWith<FizzyException.CacheMiss> { account.boards.list(requestOptions = cacheOnly) }
    }

    @Test
    fun aCredentialHeadersRepeatedValuesKeepTheirOrderInTheKey() {
        val url = "$base/999/boards.json"
        val ab = com.basecamp.fizzy.http.ETagCache.Key(url, listOf("X-Sig" to "a", "X-Sig" to "b"))
        val ba = com.basecamp.fizzy.http.ETagCache.Key(url, listOf("X-Sig" to "b", "X-Sig" to "a"))
        assertFalse(ab == ba, "an order-sensitive credential header is two identities in its two orders")
        // Header order across names is not identity.
        assertEquals(
            com.basecamp.fizzy.http.ETagCache.Key(url, listOf("Authorization" to "x", "Cookie" to "y")),
            com.basecamp.fizzy.http.ETagCache.Key(url, listOf("cookie" to "y", "authorization" to "x")),
        )
    }

    @Test
    fun aWriteIsNotTheStores() = runTest {
        val seen = Seen()
        val account = client(seen, store = true) {
            respond(board(1), HttpStatusCode.Created, headersOf(HttpHeaders.ContentType to listOf("application/json"), HttpHeaders.ETag to listOf("\"w\"")))
        }.forAccount("999")
        account.boards.create(CreateBoardBody(name = "B"), requestOptions = cacheOnly)
        account.boards.create(CreateBoardBody(name = "B"), requestOptions = cacheOnly)
        assertEquals(2, seen.requests.size, "a write under cache-only is sent")
        assertTrue(seen.requests.all { it.headers[HttpHeaders.IfNoneMatch] == null && it.headers[HttpHeaders.CacheControl] == null })
    }
}
