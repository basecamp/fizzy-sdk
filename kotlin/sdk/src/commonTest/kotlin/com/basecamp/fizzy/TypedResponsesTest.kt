package com.basecamp.fizzy

import com.basecamp.fizzy.generated.miscellaneous
import com.basecamp.fizzy.generated.models.JoinCode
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
    fun anAbsentOptionalMemberReadsAsItsDefault() = runTest {
        // The generator's convention for an optional scalar: a non-null default,
        // so absent and zero (or false) read alike, unlike Swift's optionals.
        val client = clientAnswering("""{"code": "abc123", "url": "https://fizzy.do/join/abc123"}""")
        val joinCode = client.forAccount("999").miscellaneous.joinCode()
        assertEquals(0, joinCode.usageCount)
        assertEquals(0, joinCode.usageLimit)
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
