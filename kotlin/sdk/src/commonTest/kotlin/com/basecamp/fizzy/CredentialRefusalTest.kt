package com.basecamp.fizzy

import com.basecamp.fizzy.auth.CookieAuth
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * A credential Ktor refuses as a header value must not reach the error. Ktor's
 * IllegalHeaderValueException keeps the whole value and quotes it in its
 * message, so a token or session cookie read with a stray newline reached the
 * SDK error's message, `toString()`, stack trace, cause chain and the
 * request-end hook's `RequestResult.error`.
 */
class CredentialRefusalTest {
    private val secret = "SECRETVALUE"

    private class EndSpy : FizzyHooks {
        val errors = mutableListOf<Throwable?>()
        override fun onRequestEnd(info: RequestInfo, result: RequestResult) { errors += result.error }
    }

    private fun renderings(e: Throwable?, label: String = "error", depth: Int = 0): List<Pair<String, String>> {
        if (e == null || depth > 8) return emptyList()
        val own = listOf(
            "$label.message" to (e.message ?: ""),
            "$label.toString" to e.toString(),
            "$label.stackTrace" to e.stackTraceToString(),
            "$label.hint" to ((e as? FizzyException)?.hint ?: ""),
        )
        return own + renderings(e.cause, "$label.cause", depth + 1)
    }

    private fun assertNoSecret(e: Throwable?, context: String) {
        for ((label, text) in renderings(e)) {
            assertFalse(text.contains(secret), "$context: the credential leaked into $label: $text")
        }
    }

    private fun strategies(): List<Pair<String, FizzyClientBuilder.() -> Unit>> = listOf(
        "bearer LF" to { accessToken("x\n$secret") },
        "bearer NUL" to { accessToken("x\u0000$secret") },
        "bearer SOH" to { accessToken("x\u0001$secret") },
        "cookie" to { auth(CookieAuth("x\r\n$secret")) },
    )

    @Test
    fun aCredentialKtorRefusesIsRefusedWithoutItsValue() = runTest {
        for ((name, configure) in strategies()) {
            var sent = 0
            val spy = EndSpy()
            val client = FizzyClient {
                configure()
                baseUrl = "http://localhost:3000"
                enableRetry = false
                hooks = spy
                engine = MockEngine { sent++; respond("[]", HttpStatusCode.OK) }
            }

            val e = assertFailsWith<FizzyException.Auth>(name) {
                client.httpClient.requestWithRetry(HttpMethod.Get, "http://localhost:3000/boards")
            }
            assertNull(e.cause, "$name: the refusal keeps no cause")
            assertNull(e.httpStatus, "$name: nothing was sent, so there is no status")
            assertNoSecret(e, "$name: thrown error")
            spy.errors.forEach { assertNoSecret(it, "$name: RequestResult.error") }

            val upload = assertFailsWith<FizzyException.Auth>(name) {
                client.httpClient.requestBinaryWithRetry(HttpMethod.Post, "http://localhost:3000/uploads", byteArrayOf(1), "application/octet-stream")
            }
            assertNoSecret(upload, "$name: thrown upload error")
            spy.errors.forEach { assertNoSecret(it, "$name: upload RequestResult.error") }

            assertEquals(0, sent, "$name: nothing was sent")
            client.close()
        }
    }

    @Test
    fun aProvidersOwnFailureIsNotTakenForARefusedHeader() = runTest {
        val client = FizzyClient {
            accessToken { throw IllegalArgumentException("provider failed") }
            baseUrl = "http://localhost:3000"
            enableRetry = false
            engine = MockEngine { respond("[]", HttpStatusCode.OK) }
        }

        val e = assertFailsWith<Throwable> {
            client.httpClient.requestWithRetry(HttpMethod.Get, "http://localhost:3000/boards")
        }
        assertFalse(e is FizzyException.Auth, "a provider's failure is not a refused header: $e")
        client.close()
    }

    // A provider whose own request Ktor refused is not taken for a refused
    // credential either: only BearerAuth's header write is judged, so the
    // provider's failure reaches the caller as any other provider failure does.
    @Test
    fun aProvidersOwnKtorRefusalIsNotTakenForARefusedHeader() = runTest {
        val own = IllegalHeaderValueException("provider's own", 0)
        val client = FizzyClient {
            accessToken { throw own }
            baseUrl = "http://localhost:3000"
            enableRetry = false
            engine = MockEngine { respond("[]", HttpStatusCode.OK) }
        }

        val e = assertFailsWith<Throwable> {
            client.httpClient.requestWithRetry(HttpMethod.Get, "http://localhost:3000/boards")
        }
        assertFalse(e is FizzyException.Auth, "a provider's failure is not a refused header: $e")
        assertTrue(e === own || e.cause === own, "the provider's own failure goes on as it was: $e")
        client.close()
    }
}
