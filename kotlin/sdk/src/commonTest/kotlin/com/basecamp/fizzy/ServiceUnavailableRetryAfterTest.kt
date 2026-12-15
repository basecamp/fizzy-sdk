package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertTrue

/**
 * A 503's Retry-After, as a 429's: waited out in place of the backoff when it
 * is at most 60 seconds, and past that the 503 comes back at once, unresent.
 * On the SDK's own path and on [DefaultExecutor], which share the retry loop.
 */
class ServiceUnavailableRetryAfterTest {

    private val base = "https://fizzy.do"
    private val json = headersOf(HttpHeaders.ContentType, "application/json")

    private fun unavailable(retryAfter: String, sent: MutableList<HttpRequestData>) = MockEngine { request ->
        sent += request
        if (sent.size == 1) {
            respond(
                """{"error":"Service unavailable"}""",
                HttpStatusCode.ServiceUnavailable,
                headersOf(HttpHeaders.ContentType to listOf("application/json"), HttpHeaders.RetryAfter to listOf(retryAfter)),
            )
        } else {
            respond("[]", HttpStatusCode.OK, json)
        }
    }

    private inline fun <T> FizzyClient.closing(block: (FizzyClient) -> T): T = try {
        block(this)
    } finally {
        close()
    }

    private fun client(retryAfter: String, sent: MutableList<HttpRequestData>) = FizzyClient {
        accessToken("t")
        baseUrl = base
        engine = unavailable(retryAfter, sent)
    }

    @Test
    fun aGetWaitsOutAServiceUnavailableRetryAfter() = runTest {
        for (seconds in listOf(2, 60)) {
            val sent = mutableListOf<HttpRequestData>()
            val start = testScheduler.currentTime
            client("$seconds", sent).closing { it.forAccount("999").boards.list() }
            assertEquals(2, sent.size, "Retry-After $seconds")
            assertEquals(seconds * 1000L, testScheduler.currentTime - start, "Retry-After $seconds")
        }
    }

    @Test
    fun aServiceUnavailableRetryAfterPastTheCeilingComesBackAtOnce() = runTest {
        for ((header, reported) in mapOf("61" to 61, "86400" to 86400, "99999999999" to Int.MAX_VALUE)) {
            val sent = mutableListOf<HttpRequestData>()
            val start = testScheduler.currentTime
            val e = client(header, sent).closing {
                assertFailsWith<FizzyException.Api> { it.forAccount("999").boards.list() }
            }
            assertEquals(503, e.httpStatus)
            assertEquals(FizzyException.CODE_API, e.code)
            assertEquals(1, sent.size, "Retry-After $header was resent")
            assertEquals(0L, testScheduler.currentTime - start, "Retry-After $header was waited on")
            assertTrue(e.hint.orEmpty().contains("$reported"), "Retry-After $header not carried: ${e.hint}")
        }
    }

    @Test
    fun aServiceUnavailableWithAnErrorDescriptionCarriesBothItAndTheRetryAfter() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val e = FizzyClient {
            accessToken("t")
            baseUrl = base
            engine = MockEngine { request ->
                sent += request
                respond(
                    """{"error":"Service unavailable","error_description":"Down for maintenance"}""",
                    HttpStatusCode.ServiceUnavailable,
                    headersOf(HttpHeaders.ContentType to listOf("application/json"), HttpHeaders.RetryAfter to listOf("120")),
                )
            }
        }.closing {
            assertFailsWith<FizzyException.Api> { it.forAccount("999").boards.list() }
        }
        assertEquals(1, sent.size)
        assertTrue(e.hint.orEmpty().contains("Down for maintenance"), "error_description dropped: ${e.hint}")
        assertTrue(e.hint.orEmpty().contains("120"), "Retry-After dropped: ${e.hint}")
    }

    @Test
    fun aZeroOrUnparsableServiceUnavailableRetryAfterKeepsTheBackoff() = runTest {
        for (header in listOf("0", "soon", "-5")) {
            val sent = mutableListOf<HttpRequestData>()
            val delays = mutableListOf<Long>()
            FizzyClient {
                accessToken("t")
                baseUrl = base
                engine = unavailable(header, sent)
                hooks = object : FizzyHooks {
                    override fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) { delays += delayMs }
                }
            }.closing { it.forAccount("999").boards.list() }
            assertEquals(2, sent.size, "Retry-After $header")
            // The client's base delay (1 s) plus jitter under 100 ms.
            assertTrue(delays.single() in 1000L until 1100L, "Retry-After $header waited ${delays.single()} ms")
        }
    }

    private fun stackRequest(method: HttpMethod, idempotent: Boolean, policy: RetryPolicy = RetryPolicy.OPERATION_DEFAULT) =
        ExecutorRequest(
            OperationInfo(service = "Boards", operation = "ListBoards", resourceType = "board", isMutation = method != HttpMethod.Get),
            method, "$base/999/boards.json", Headers.Empty, null, idempotent, RequestOptions.Default, policy,
        )

    @Test
    fun theDefaultExecutorWaitsOutAServiceUnavailableRetryAfter() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val start = testScheduler.currentTime
        val response = DefaultExecutor { accessToken("t"); baseUrl = base; engine = unavailable("2", sent) }
            .use { it.execute(stackRequest(HttpMethod.Get, true)) }
        assertEquals(200, response.status)
        assertEquals(2, sent.size)
        assertEquals(2000L, testScheduler.currentTime - start)
    }

    @Test
    fun theDefaultExecutorReturnsAServiceUnavailableRetryAfterPastTheCeilingUnresent() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val start = testScheduler.currentTime
        val response = DefaultExecutor { accessToken("t"); baseUrl = base; engine = unavailable("86400", sent) }
            .use { it.execute(stackRequest(HttpMethod.Get, true)) }
        assertEquals(503, response.status)
        assertEquals("86400", response.headers[HttpHeaders.RetryAfter])
        assertEquals(1, sent.size)
        assertEquals(0L, testScheduler.currentTime - start)
    }

    @Test
    fun aWriteNotMarkedIdempotentIsSentOnceWhateverTheRetryAfter() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val response = DefaultExecutor { accessToken("t"); baseUrl = base; engine = unavailable("2", sent) }
            .use { it.execute(stackRequest(HttpMethod.Post, false)) }
        assertIs<ExecutorResponse>(response)
        assertEquals(503, response.status)
        assertEquals(1, sent.size)
    }
}
