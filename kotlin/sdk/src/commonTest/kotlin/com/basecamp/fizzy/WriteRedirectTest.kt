package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.services.CreateBoardBody
import com.basecamp.fizzy.generated.services.UpdateBoardBody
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
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * A redirect answering a write (any method but GET or HEAD) is never followed,
 * on any origin and whatever its status (basecamp-sdk SPEC §13 "Redirect
 * Handling", #1217): a 307 or 308 would resend the body to a target the caller
 * never chose, and a 301, 302 or 303 would become a bodiless GET whose 200
 * reads as the write's success. The 3xx comes back as the answer and surfaces
 * as api_error carrying its status and request id, sent once and never
 * retried. The usage refusals for an off-origin, userinfo-carrying or
 * unparsable Location come first, for writes too.
 *
 * Each engine answers the first request with the redirect and every later one
 * with a success, so a follower fails on the request count, not by luck.
 */
class WriteRedirectTest {

    private val base = "https://fizzy.do"
    private val board = """{"id":"1","name":"Board","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/boards/1"}"""
    private val redirectStatuses = listOf(
        HttpStatusCode.MovedPermanently, HttpStatusCode.Found, HttpStatusCode.SeeOther,
        HttpStatusCode.TemporaryRedirect, HttpStatusCode.PermanentRedirect,
    )

    private fun redirectOnce(
        sent: MutableList<HttpRequestData>,
        status: HttpStatusCode,
        location: String,
        requestId: String = "req-${status.value}",
        then: HttpStatusCode = HttpStatusCode.OK,
    ) = MockEngine { request ->
        sent += request
        if (sent.size == 1) {
            respond("", status, headersOf(HttpHeaders.Location to listOf(location), "X-Request-Id" to listOf(requestId)))
        } else {
            respond(board, then, headersOf(HttpHeaders.ContentType, "application/json"))
        }
    }

    private fun client(engine: MockEngine) = FizzyClient {
        accessToken("secret")
        baseUrl = base
        this.engine = engine
    }

    private fun assertApiError(e: FizzyException.Api, status: Int, requestId: String, label: String) {
        assertEquals(FizzyException.CODE_API, e.code, label)
        assertEquals(status, e.httpStatus, label)
        assertEquals(requestId, e.requestId, label)
        assertFalse(e.retryable, label)
    }

    /** conformance/tests/security.json: "A same-origin redirect of an API write is not followed". */
    @Test
    fun aPatchAnswered302IsNotFollowed() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client(redirectOnce(sent, HttpStatusCode.Found, "/999/boards/2.json", "req-302"))
        val e = assertFailsWith<FizzyException.Api> {
            client.forAccount("999").boards.update("1", UpdateBoardBody(name = "Redirected"))
        }
        assertEquals(1, sent.size, sent.joinToString { "${it.method.value} ${it.url}" })
        assertEquals(HttpMethod.Patch, sent.single().method)
        assertApiError(e, 302, "req-302", "PATCH 302")
        client.close()
    }

    /** conformance/tests/security.json: "A same-origin 307 answering an API POST is not followed". */
    @Test
    fun aPostAnswered307IsNotFollowed() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val client = client(redirectOnce(sent, HttpStatusCode.TemporaryRedirect, "/999/boards/elsewhere.json", "req-307", HttpStatusCode.Created))
        val e = assertFailsWith<FizzyException.Api> {
            client.forAccount("999").boards.create(CreateBoardBody(name = "New Board"))
        }
        assertEquals(1, sent.size, sent.joinToString { "${it.method.value} ${it.url}" })
        assertEquals(HttpMethod.Post, sent.single().method)
        assertApiError(e, 307, "req-307", "POST 307")
        client.close()
    }

    @Test
    fun noWriteIsFollowedWhateverTheRedirectStatus() = runTest {
        val writes: List<Pair<String, suspend (FizzyClient) -> Unit>> = listOf(
            "POST" to { c -> c.forAccount("999").boards.create(CreateBoardBody(name = "n")) },
            "PATCH" to { c -> c.forAccount("999").boards.update("1", UpdateBoardBody(name = "n")) },
            "DELETE" to { c -> c.forAccount("999").boards.delete("1") },
        )
        for (status in redirectStatuses) {
            for ((method, call) in writes) {
                // Absolute and relative, both on the API origin.
                for (location in listOf("$base/999/boards/2.json", "/999/boards/2.json")) {
                    val label = "$method ${status.value} $location"
                    val sent = mutableListOf<HttpRequestData>()
                    val client = client(redirectOnce(sent, status, location))
                    val e = assertFailsWith<FizzyException.Api>(label) { call(client) }
                    assertEquals(1, sent.size, "$label: ${sent.map { "${it.method.value} ${it.url}" }}")
                    assertEquals(method, sent.single().method.value, label)
                    assertApiError(e, status.value, "req-${status.value}", label)
                    client.close()
                }
            }
        }
    }

    @Test
    fun aReadsSameOriginRedirectIsStillFollowed() = runTest {
        for (status in redirectStatuses) {
            val sent = mutableListOf<HttpRequestData>()
            val client = client(redirectOnce(sent, status, "/999/boards/2.json"))
            val got = client.forAccount("999").boards.get("1")
            assertEquals("Board", got.name)
            assertEquals(2, sent.size, "${status.value}")
            assertEquals(HttpMethod.Get, sent[1].method)
            assertEquals("/999/boards/2.json", sent[1].url.encodedPath)
            client.close()
        }
    }

    /** The usage refusals stay first: a write's off-origin, userinfo or unparsable Location is refused as before. */
    @Test
    fun aWritesLocationRefusalsComeFirst() = runTest {
        val refusals = listOf(
            "https://storage.test/collect?sig=1" to "Redirect off the Fizzy origin to https://storage.test refused",
            "https://user:pw@fizzy.do/999/boards/2.json" to "Redirect to a Location carrying userinfo refused",
            "https://fizzy.do:notaport/999/boards/2.json" to "Redirect to an unparsable Location refused",
        )
        for (status in listOf(HttpStatusCode.Found, HttpStatusCode.TemporaryRedirect)) {
            for ((location, message) in refusals) {
                val label = "${status.value} $location"
                val sent = mutableListOf<HttpRequestData>()
                val client = client(redirectOnce(sent, status, location))
                val e = assertFailsWith<FizzyException.Usage>(label) {
                    client.forAccount("999").boards.update("1", UpdateBoardBody(name = "n"))
                }
                assertEquals(message, e.message, label)
                assertEquals(1, sent.size, label)
                client.close()
            }
        }
    }

    private fun writeRequest(method: HttpMethod, path: String) = ExecutorRequest(
        OperationInfo(service = "Boards", operation = "UpdateBoard", resourceType = "board", isMutation = true),
        method, "$base$path", Headers.build { append(HttpHeaders.ContentType, "application/json") },
        RequestBody.bytes("""{"name":"n"}""".encodeToByteArray(), "application/json"),
        method != HttpMethod.Post, RequestOptions.Default,
    )

    /**
     * A caller's retry policy that lists a redirect status does not resend a
     * write its 3xx answered: the 3xx is terminal for any method but GET and
     * HEAD, whatever the declared set. The server answers every attempt with
     * the 3xx, so a resend would show as a second request.
     */
    @Test
    fun aRetryPolicyListingARedirectStatusDoesNotResendAWrite() = runTest {
        val policy = RetryPolicy(maxAttempts = 3, retryOn = setOf(302, 307, 503), baseDelayMs = 1, backoff = RetryPolicy.Backoff.Constant)
        for (status in listOf(HttpStatusCode.Found, HttpStatusCode.TemporaryRedirect)) {
            for (method in listOf(HttpMethod.Patch, HttpMethod.Put, HttpMethod.Delete, HttpMethod.Post)) {
                val label = "${method.value} ${status.value}"
                val sent = mutableListOf<HttpRequestData>()
                val executor = DefaultExecutor {
                    accessToken("secret")
                    baseUrl = base
                    engine = MockEngine { request ->
                        sent += request
                        respond("", status, headersOf(HttpHeaders.Location to listOf("/999/boards/2.json"), "X-Request-Id" to listOf("req-${status.value}")))
                    }
                }
                val write = writeRequest(method, "/999/boards/1")
                // Idempotent on the caller's word, POST included, so only the redirect rule can stop the resend.
                val request = ExecutorRequest(
                    write.operation, write.method, write.url, write.headers, write.body,
                    idempotent = true, requestOptions = write.requestOptions, retryPolicy = policy,
                )
                val response = executor.execute(request)
                assertEquals(status.value, response.status, label)
                assertEquals(1, sent.size, "$label: sent ${sent.size} times")
                executor.close()
            }
        }
    }

    /** DefaultExecutor returns a write's 3xx whole, sent once, nothing sent to its Location. */
    @Test
    fun theDefaultExecutorReturnsAWritesRedirect() = runTest {
        for (status in redirectStatuses) {
            for (method in listOf(HttpMethod.Post, HttpMethod.Put, HttpMethod.Patch, HttpMethod.Delete)) {
                val label = "${method.value} ${status.value}"
                val sent = mutableListOf<HttpRequestData>()
                val executor = DefaultExecutor {
                    accessToken("secret")
                    baseUrl = base
                    engine = redirectOnce(sent, status, "/999/boards/2.json")
                }
                val response = executor.execute(writeRequest(method, "/999/boards/1"))
                assertEquals(status.value, response.status, label)
                assertEquals("/999/boards/2.json", response.headers[HttpHeaders.Location], label)
                assertEquals("req-${status.value}", response.headers["X-Request-Id"], label)
                assertEquals(1, sent.size, label)
                executor.close()
            }
        }
    }

    /** A client on an executor wrapping DefaultExecutor surfaces the 3xx as api_error, after one execute. */
    @Test
    fun aClientOnTheDefaultExecutorSurfacesAWritesRedirectAsApiError() = runTest {
        for ((status, call) in listOf<Pair<HttpStatusCode, suspend (FizzyClient) -> Unit>>(
            HttpStatusCode.Found to { c -> c.forAccount("999").boards.update("1", UpdateBoardBody(name = "n")) },
            HttpStatusCode.TemporaryRedirect to { c -> c.forAccount("999").boards.create(CreateBoardBody(name = "n")) },
        )) {
            val label = "${status.value}"
            val sent = mutableListOf<HttpRequestData>()
            val stack = DefaultExecutor {
                accessToken("secret")
                baseUrl = base
                engine = redirectOnce(sent, status, "/999/boards/2.json")
            }
            var executes = 0
            val client = FizzyClient {
                baseUrl = base
                executor = RequestExecutor { request -> executes++; stack.execute(request) }
            }
            val e = assertFailsWith<FizzyException.Api>(label) { call(client) }
            assertApiError(e, status.value, "req-${status.value}", label)
            assertEquals(1, executes, label)
            assertEquals(1, sent.size, label)
            assertTrue(sent.single().method != HttpMethod.Get, label)
            client.close()
            stack.close()
        }
    }
}
