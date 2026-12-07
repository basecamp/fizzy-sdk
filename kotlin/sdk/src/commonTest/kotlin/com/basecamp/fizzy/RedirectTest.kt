package com.basecamp.fizzy

import com.basecamp.fizzy.auth.CookieAuth
import com.basecamp.fizzy.generated.boards
import io.ktor.client.HttpClient
import io.ktor.client.plugins.HttpRedirect
import io.ktor.client.request.get
import io.ktor.client.engine.mock.*
import io.ktor.client.request.HttpRequestBuilder
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.header
import io.ktor.http.*
import kotlinx.coroutines.Job
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * A redirect off the Fizzy origin is refused before anything is sent there, so no
 * credential the auth strategy set — Authorization, Cookie, or a header of the
 * caller's own — can follow it.
 */
class RedirectTest {

    private val board = """{"id":"abc123","name":"Board","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/boards/abc123"}"""

    private val strategies: Map<String, AuthStrategy> = mapOf(
        "bearer" to BearerAuth(StaticTokenProvider("bearer-secret")),
        "cookie" to CookieAuth("session-secret"),
        "custom" to object : AuthStrategy {
            override suspend fun authenticate(request: HttpRequestBuilder) {
                request.header("X-Api-Key", "custom-secret")
            }
        },
    )

    private fun redirectingEngine(sent: MutableList<HttpRequestData>, location: String) = MockEngine { request ->
        sent += request
        if (request.url.host == "fizzy.do" && request.url.encodedPath == "/999/boards/abc123") {
            respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, location))
        } else {
            respond(board, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
        }
    }

    private suspend fun assertRefused(client: FizzyClient, sent: List<HttpRequestData>, label: String) {
        val outcome = runCatching { client.forAccount("999").boards.get("abc123") }
        // The foreign origin first: what reached it is the evidence of a leak.
        val foreign = sent.filter { it.url.host != "fizzy.do" }
        assertTrue(
            foreign.isEmpty(),
            "$label: foreign origin received ${foreign.size} request(s): " +
                foreign.joinToString { it.headers.entries().toString() },
        )
        val ex = assertFailsWith<FizzyException.Usage>(label) { outcome.getOrThrow() }
        assertEquals(1, sent.size, "$label: a refused redirect is not retried")
        assertFalse(ex.retryable, label)
        assertTrue(ex.message!!.contains("https://storage.test"), "$label: ${ex.message}")
        assertFalse(ex.message!!.contains("/collect"), "$label: ${ex.message}")
    }

    @Test
    fun aRedirectOffTheOriginIsRefusedWithNothingSentThere() = runTest {
        for ((name, strategy) in strategies) {
            val sent = mutableListOf<HttpRequestData>()
            val client = FizzyClient {
                auth(strategy)
                baseUrl = "https://fizzy.do"
                engine = redirectingEngine(sent, "https://storage.test/collect?sig=1")
            }
            assertRefused(client, sent, name)
            client.close()
        }
    }

    @Test
    fun aRedirectOffTheOriginIsRefusedOnACallersOwnHttpClient() = runTest {
        for ((name, strategy) in strategies) {
            val sent = mutableListOf<HttpRequestData>()
            val external = HttpClient(redirectingEngine(sent, "https://storage.test/collect?sig=1"))
            val client = FizzyClient {
                auth(strategy)
                baseUrl = "https://fizzy.do"
                httpClient = external
            }
            assertRefused(client, sent, "external $name")
            client.close()
            external.close()
        }
    }

    @Test
    fun aRedirectOnTheSameOriginIsFollowedWithCredentials() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = FizzyClient {
            auth(CookieAuth("session-secret"))
            baseUrl = "https://fizzy.do"
            engine = redirectingEngine(sent, "/999/boards/moved")
        }
        val result = client.forAccount("999").boards.get("abc123")
        assertEquals("abc123", result.id)
        assertEquals(listOf("/999/boards/abc123", "/999/boards/moved"), sent.map { it.url.encodedPath })
        assertEquals("session_token=session-secret", sent[1].headers[HttpHeaders.Cookie])
        client.close()
    }

    @Test
    fun aSameOriginHopTakesTheLocationsQueryNotTheRequests() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = FizzyClient {
            auth(CookieAuth("session-secret"))
            baseUrl = "https://fizzy.do"
            engine = redirectingEngine(sent, "/999/boards/moved")
        }
        client.httpClient.request(HttpMethod.Get, "https://fizzy.do/999/boards/abc123?page=2")
        assertEquals("page=2", sent[0].url.encodedQuery)
        assertEquals("/999/boards/moved", sent[1].url.encodedPath)
        assertEquals("", sent[1].url.encodedQuery, "Ktor's HttpRedirect clears the query before taking the Location")
        client.close()
    }

    @Test
    fun aRedirectOffTheOriginIsRefusedOnAPostToo() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = FizzyClient {
            auth(CookieAuth("session-secret"))
            baseUrl = "https://fizzy.do"
            engine = redirectingEngine(sent, "https://storage.test/collect?sig=1")
        }
        val ex = assertFailsWith<FizzyException.Usage> {
            client.httpClient.requestWithRetry(HttpMethod.Post, "https://fizzy.do/999/boards/abc123", "{}")
        }
        assertEquals(1, sent.size)
        assertTrue(ex.message!!.contains("https://storage.test"), ex.message)
        client.close()
    }

    /** Redirects the first request it sees to [location]; answers every later one with the board. */
    private fun redirectOnceEngine(sent: MutableList<HttpRequestData>, location: String) = MockEngine { request ->
        sent += request
        if (sent.size == 1) {
            respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, location))
        } else {
            respond(board, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
        }
    }

    private fun okEngine() = MockEngine { respond(board, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json")) }

    private fun activeChildren(engine: io.ktor.client.engine.HttpClientEngine): Int =
        engine.coroutineContext[Job]!!.children.count { it.isActive }

    @Test
    fun aCallersClientThatInstalledHttpRedirectIsRefusedAtConstruction() = runTest {
        val engine = okEngine()
        val following = HttpClient(engine) { install(HttpRedirect) }
        val baseline = activeChildren(engine)
        val ex = assertFailsWith<IllegalArgumentException> {
            FizzyClient {
                accessToken("t")
                baseUrl = "https://fizzy.do"
                httpClient = following
            }
        }
        assertTrue(ex.message!!.contains("HttpRedirect"), ex.message)
        assertEquals(baseline, activeChildren(engine), "a refused construction leaves no wrapper behind")
        following.close()

        // Ktor's default install (followRedirects, never install()ed) is not refused.
        val plain = HttpClient(okEngine())
        val client = FizzyClient {
            accessToken("t")
            baseUrl = "https://fizzy.do"
            httpClient = plain
        }
        assertEquals("abc123", client.forAccount("999").boards.get("abc123").id)
        client.close()
        plain.close()
    }

    @Test
    fun closingFizzyClientsOverACallersClientLeavesTheirEngineAsItFoundIt() = runTest {
        val engine = okEngine()
        val external = HttpClient(engine)
        val baseline = activeChildren(engine)
        repeat(5) {
            val client = FizzyClient {
                accessToken("t")
                baseUrl = "https://fizzy.do"
                httpClient = external
            }
            client.forAccount("999").boards.get("abc123")
            client.close()
        }
        assertEquals(baseline, activeChildren(engine), "each FizzyClient's wrapper job ends with close()")
        assertEquals(HttpStatusCode.OK, external.get("https://fizzy.do/999/boards/abc123").status)
        external.close()
    }

    @Test
    fun aCallersFactoryBuiltClientStillClosesItsEngineAfterFizzyClientsClose() = runTest {
        // Factory form: Ktor's config{} carries engine ownership into the wrapper,
        // which holds a reference on the engine until its job ends.
        val external = HttpClient(MockEngine) {
            engine { addHandler { respond(board, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json")) } }
        }
        repeat(3) {
            FizzyClient {
                accessToken("t")
                baseUrl = "https://fizzy.do"
                httpClient = external
            }.close()
        }
        assertEquals(HttpStatusCode.OK, external.get("https://fizzy.do/999/boards/abc123").status)
        external.close()
        assertFalse(external.engine.coroutineContext[Job]!!.isActive, "the caller's close() closes the engine it owns")
    }

    @Test
    fun aSameOriginHopRemovesDotSegmentsAsKtorDoes() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = FizzyClient {
            accessToken("t")
            baseUrl = "https://fizzy.do"
            engine = redirectOnceEngine(sent, "../moved")
        }
        client.httpClient.request(HttpMethod.Get, "https://fizzy.do/999/boards/abc123")
        assertEquals(listOf("/999/boards/abc123", "/999/moved"), sent.map { it.url.encodedPath })
        client.close()
    }

    @Test
    fun aQueryOnlyLocationKeepsTheRequestPathAsIs() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = FizzyClient {
            accessToken("t")
            baseUrl = "https://fizzy.do"
            engine = redirectOnceEngine(sent, "?page=3")
        }
        client.httpClient.request(HttpMethod.Get, "https://fizzy.do/999/./boards/abc123")
        assertEquals("/999/./boards/abc123", sent[0].url.encodedPath)
        assertEquals("/999/./boards/abc123", sent[1].url.encodedPath, "a reference without a path keeps the path, dot segments and all")
        assertEquals("page=3", sent[1].url.encodedQuery)
        client.close()
    }

    @Test
    fun aSameOriginLocationCarryingUserinfoIsRefusedWithoutIt() = runTest {
        for (location in listOf(
            "https://someone:hunter2@fizzy.do/999/boards/moved",
            "https://someone@fizzy.do/999/boards/moved",
            "https://:hunter2@fizzy.do/999/boards/moved",
        )) {
            val sent = mutableListOf<HttpRequestData>()
            val client = FizzyClient {
                accessToken("t")
                baseUrl = "https://fizzy.do"
                engine = redirectOnceEngine(sent, location)
            }
            val ex = assertFailsWith<FizzyException.Usage>(location) {
                client.httpClient.requestWithRetry(HttpMethod.Get, "https://fizzy.do/999/boards/abc123")
            }
            assertEquals(1, sent.size, location)
            assertFalse(ex.message!!.contains("off the Fizzy origin"), "$location: ${ex.message}")
            assertTrue(ex.message!!.contains("userinfo"), "$location: ${ex.message}")
            assertFalse(ex.message!!.contains("hunter2") || ex.message!!.contains("someone"), "$location: ${ex.message}")
            client.close()
        }
    }

    @Test
    fun anOffOriginLocationCarryingUserinfoNamesOnlyTheOrigin() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = FizzyClient {
            accessToken("t")
            baseUrl = "https://fizzy.do"
            engine = redirectOnceEngine(sent, "https://someone:hunter2@storage.test/collect")
        }
        val ex = assertFailsWith<FizzyException.Usage> {
            client.httpClient.requestWithRetry(HttpMethod.Get, "https://fizzy.do/999/boards/abc123")
        }
        assertEquals(1, sent.size)
        assertTrue(ex.message!!.contains("https://storage.test"), ex.message)
        assertFalse(ex.message!!.contains("hunter2") || ex.message!!.contains("someone"), ex.message)
        client.close()
    }

    @Test
    fun anOpaqueLocationIsRefusedWithoutEchoingIt() = runTest {
        for (location in listOf("data:text/plain,hunter2", "about:hunter2", "javascript:hunter2()")) {
            val sent = mutableListOf<HttpRequestData>()
            val client = FizzyClient {
                accessToken("t")
                baseUrl = "https://fizzy.do"
                engine = redirectingEngine(sent, location)
            }
            val ex = assertFailsWith<FizzyException.Usage>(location) { client.forAccount("999").boards.get("abc123") }
            assertFalse(ex.message!!.contains("hunter2"), "$location: ${ex.message}")
            assertEquals(1, sent.size, location)
            client.close()
        }
    }

    @Test
    fun aBlankLocationIsNotFollowed() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = FizzyClient {
            accessToken("t")
            baseUrl = "https://fizzy.do"
            engine = redirectingEngine(sent, "   ")
        }
        runCatching { client.forAccount("999").boards.get("abc123") }
        assertEquals(1, sent.size)
        client.close()
    }

    // https to http on the same host is a different origin, so it is refused as any
    // other hop off the origin is: on the first hop or a later one, and before a 307 or
    // 308 could resend the body in plaintext (basecamp/basecamp-sdk#1178).
    @Test
    fun aRedirectDownToHttpIsRefusedOnAnyHop() = runTest {
        for (status in listOf(HttpStatusCode.MovedPermanently, HttpStatusCode.Found, HttpStatusCode.TemporaryRedirect, HttpStatusCode.PermanentRedirect)) {
            for (laterHop in listOf(false, true)) {
                val label = "${status.value}${if (laterHop) " on a later hop" else ""}"
                val sent = mutableListOf<HttpRequestData>()
                val client = FizzyClient {
                    accessToken("bearer-secret")
                    baseUrl = "https://fizzy.do"
                    engine = MockEngine { request ->
                        sent += request
                        val location = if (laterHop && request.url.encodedPath == "/999/boards/abc123") {
                            "/999/boards/moved"
                        } else {
                            "http://fizzy.do/999/boards/abc123?sig=1"
                        }
                        respond("", status, headersOf(HttpHeaders.Location, location))
                    }
                }
                val ex = assertFailsWith<FizzyException.Usage>(label) { client.forAccount("999").boards.get("abc123") }
                assertTrue(sent.all { it.url.protocol == URLProtocol.HTTPS }, "$label: sent ${sent.map { it.url }}")
                assertEquals(if (laterHop) 2 else 1, sent.size, label)
                assertFalse(ex.retryable, label)
                assertTrue(ex.message!!.contains("http://fizzy.do"), "$label: ${ex.message}")
                assertFalse(ex.message!!.contains("sig"), "$label: ${ex.message}")
                client.close()
            }
        }
    }
}
