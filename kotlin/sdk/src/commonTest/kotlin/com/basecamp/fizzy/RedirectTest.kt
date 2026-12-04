package com.basecamp.fizzy

import com.basecamp.fizzy.auth.CookieAuth
import com.basecamp.fizzy.generated.boards
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.*
import io.ktor.client.request.HttpRequestBuilder
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.header
import io.ktor.http.*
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
}
