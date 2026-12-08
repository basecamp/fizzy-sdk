package com.basecamp.fizzy

import com.basecamp.fizzy.generated.miscellaneous
import com.basecamp.fizzy.generated.models.JoinCode
import com.basecamp.fizzy.generated.services.UpdateJoinCodeBody
import io.ktor.http.content.TextContent
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.SerializationException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertTrue

/**
 * Every Kotlin operation with a body returns a model, as Swift's does. GetJoinCode
 * was the one that returned `JsonElement`; it now returns [JoinCode], so a body
 * missing a required member fails through the decode seam instead of passing
 * through unchecked.
 */
class TypedResponsesTest {

    private fun clientAnswering(body: String) = FizzyClient {
        accessToken("test-token")
        baseUrl = "https://fizzy.do"
        engine = MockEngine { respond(body, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json")) }
        enableRetry = false
    }

    @Test
    fun theJoinCodeReadIsTyped() = runTest {
        val client = clientAnswering(
            """{"code": "abc123", "url": "https://fizzy.do/join/abc123", "usage_count": 3, "usage_limit": 10, "active": true}""",
        )
        val joinCode: JoinCode = client.forAccount("999").miscellaneous.joinCode()
        assertEquals(JoinCode(code = "abc123", url = "https://fizzy.do/join/abc123", usageCount = 3, usageLimit = 10, active = true), joinCode)
        client.close()
    }

    @Test
    fun theJoinCodeCountersHoldEveryLimitFizzyAccepts() = runTest {
        // Fizzy stores both counters as bigints and accepts a usage_limit up to
        // 10,000,000,000, past what a 32-bit member holds.
        val client = clientAnswering(
            """{"code": "abc123", "url": "https://fizzy.do/join/abc123", "usage_count": 2147483648, "usage_limit": 10000000000, "active": true}""",
        )
        val joinCode = client.forAccount("999").miscellaneous.joinCode()
        assertEquals(2_147_483_648L, joinCode.usageCount)
        assertEquals(10_000_000_000L, joinCode.usageLimit)
        client.close()
    }

    @Test
    fun anUpdateSendsAUsageLimitPast32Bits() = runTest {
        val sent = mutableListOf<String>()
        val client = FizzyClient {
            accessToken("test-token")
            baseUrl = "https://fizzy.do"
            engine = MockEngine { request ->
                sent += (request.body as TextContent).text
                respond("", HttpStatusCode.NoContent)
            }
            enableRetry = false
        }
        client.forAccount("999").miscellaneous.updateJoinCode(UpdateJoinCodeBody(usageLimit = 10_000_000_000L))
        assertEquals(listOf("""{"usage_limit":10000000000}"""), sent)
        client.close()
    }

    @Test
    fun anAbsentOptionalMemberReadsAsItsDefault() = runTest {
        // The generator's convention for an optional scalar: a non-null default,
        // so absent and zero (or false) read alike, unlike Swift's optionals.
        val client = clientAnswering("""{"code": "abc123", "url": "https://fizzy.do/join/abc123"}""")
        val joinCode = client.forAccount("999").miscellaneous.joinCode()
        assertEquals(0L, joinCode.usageCount)
        assertEquals(0L, joinCode.usageLimit)
        assertEquals(false, joinCode.active)
        client.close()
    }

    @Test
    fun aJoinCodeMissingARequiredMemberIsAnApiError() = runTest {
        for (body in listOf(
            """{"url": "https://fizzy.do/join/abc123", "usage_limit": 10}""",
            """{"code": "abc123", "usage_limit": 10}""",
            """[]""",
        )) {
            val client = clientAnswering(body)
            val error = assertFailsWith<FizzyException.Api>(body) { client.forAccount("999").miscellaneous.joinCode() }
            assertEquals("Malformed response body (HTTP 200)", error.message)
            assertTrue(!error.retryable)
            assertIs<SerializationException>(error.cause)
            client.close()
        }
    }
}
