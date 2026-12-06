package com.basecamp.fizzy

import com.basecamp.fizzy.generated.cards
import com.basecamp.fizzy.generated.models.Card
import com.basecamp.fizzy.generated.users
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlin.time.Instant

/**
 * A malformed `format: date-time` value is a decode failure like any other:
 * every Instant member fails as a [SerializationException], never as the
 * stdlib's InstantFormatException (an IllegalArgumentException), and a 2xx
 * body carrying one fails a read as [FizzyException.Api].
 */
class WireInstantTest {

    private val plain = Json { ignoreUnknownKeys = true }

    private fun cardJson(createdAt: String = "2026-03-25T09:00:00Z") = """{
        "id": "c1", "number": 7, "title": "Ship it", "status": "published",
        "has_attachments": false, "closed": false, "postponed": false, "golden": false,
        "created_at": "$createdAt", "url": "https://fizzy.do/999/cards/7"
    }"""

    private val badInstants = listOf(
        "not-a-date", "2026-03-25", "2026-13-25T09:00:00Z", "2026-03-25T09:00:00",
        "2026-03-25T09:00:00Zjunk", "", "1774429200",
    )

    @Test
    fun aMalformedInstantInAModelIsASerializationException() {
        // The same document with a good instant decodes, so the failure is the instant's.
        assertEquals(Instant.parse("2026-03-25T09:00:00Z"), plain.decodeFromString(Card.serializer(), cardJson()).createdAt)
        for (bad in badInstants) {
            val e = assertFailsWith<SerializationException>(bad) { plain.decodeFromString(Card.serializer(), cardJson(createdAt = bad)) }
            assertTrue("RFC 3339" in e.message.orEmpty(), "$bad: ${e.message}")
        }
    }

    @Test
    fun aNumberWhereAnInstantBelongsIsASerializationException() {
        val json = cardJson().replace("\"2026-03-25T09:00:00Z\"", "1774429200")
        assertFailsWith<SerializationException> { plain.decodeFromString(Card.serializer(), json) }
    }

    private fun mockClient(body: String) = FizzyClient {
        accessToken("test-token")
        baseUrl = "https://fizzy.do"
        engine = MockEngine { respond(body, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json")) }
        enableRetry = false
    }

    @Test
    fun aMalformedInstantInA200BodyIsAnApiError() = runTest {
        val client = mockClient(cardJson(createdAt = "not-a-date"))
        val error = assertFailsWith<FizzyException.Api> { client.forAccount("999").cards.get(7L) }
        assertEquals(FizzyException.CODE_API, error.code)
        assertEquals(200, error.httpStatus)
        assertFalse(error.retryable)
        assertIs<SerializationException>(error.cause)
        // The message is fixed: no body text in it.
        assertFalse("not-a-date" in error.message.orEmpty(), error.message)
        client.close()
    }

    @Test
    fun aMalformedInstantInAListPageIsAnApiErrorToo() = runTest {
        val user = """{"id": "u1", "name": "J", "role": "owner", "active": true, "email_address": "j@example.com",
            "created_at": "yesterday", "url": "https://fizzy.do/999/users/u1"}"""
        val client = mockClient("[$user]")
        val error = assertFailsWith<FizzyException.Api> { client.forAccount("999").users.list() }
        assertIs<SerializationException>(error.cause)
        client.close()
    }
}
