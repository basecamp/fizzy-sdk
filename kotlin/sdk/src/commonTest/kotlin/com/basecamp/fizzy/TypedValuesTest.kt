package com.basecamp.fizzy

import com.basecamp.fizzy.generated.cards
import com.basecamp.fizzy.generated.miscellaneous
import com.basecamp.fizzy.generated.models.AccessToken
import com.basecamp.fizzy.generated.models.AccessTokenPermission
import com.basecamp.fizzy.generated.models.BoardAccessUser
import com.basecamp.fizzy.generated.models.BoardInvolvement
import com.basecamp.fizzy.generated.models.BundleEmailFrequency
import com.basecamp.fizzy.generated.models.Card
import com.basecamp.fizzy.generated.models.CardStatus
import com.basecamp.fizzy.generated.models.DataExport
import com.basecamp.fizzy.generated.models.ExportStatus
import com.basecamp.fizzy.generated.models.Notification
import com.basecamp.fizzy.generated.models.User
import com.basecamp.fizzy.generated.models.UserRole
import com.basecamp.fizzy.generated.models.WebhookDelivery
import com.basecamp.fizzy.generated.models.WebhookDeliveryState
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotSame
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue
import kotlin.time.Instant

/**
 * Typed values: `format: date-time` members are [Instant]s and every
 * `x-fizzy-open-enum` component is an open enum.
 *
 * Every decode here goes through a bare [Json] the test builds itself, not the
 * SDK's configured instance: decoding is the type's job, so a consumer
 * re-decoding cached models with its own decoder gets the same values.
 */
class TypedValuesTest {

    private val plain = Json { ignoreUnknownKeys = true }
    private val withDefaults = Json { encodeDefaults = true }

    private fun cardJson(status: String = "published", createdAt: String = "2026-03-25T09:00:00.123+05:30", lastActiveAt: String = "2026-03-25T15:11:04Z") = """{
        "id": "c1", "number": 7, "title": "Ship it", "status": "$status",
        "has_attachments": false, "closed": false, "postponed": false, "golden": false,
        "created_at": "$createdAt", "last_active_at": "$lastActiveAt", "url": "https://fizzy.do/999/cards/7"
    }"""

    private fun userJson(role: String) = """{
        "id": "u1", "name": "Jason", "role": "$role", "active": true,
        "email_address": "jason@example.com", "created_at": "2025-12-05T19:36:35.401Z",
        "url": "https://fizzy.do/999/users/u1"
    }"""

    private fun <T> reencoded(serializer: KSerializer<T>, value: T) =
        plain.parseToJsonElement(plain.encodeToString(serializer, value)).jsonObject

    // -- Open enums --

    @Test
    fun unknownCardStatusDecodesAndReencodesRaw() {
        val card = plain.decodeFromString(Card.serializer(), cardJson(status = "archived"))
        assertEquals("archived", card.status.value)
        assertFalse(card.status.isKnown)
        assertTrue(card.status !in CardStatus.entries)
        assertEquals("archived", card.status.toString())
        assertEquals("archived", reencoded(Card.serializer(), card)["status"]!!.jsonPrimitive.content)
    }

    @Test
    fun knownCardStatusDecodesAsItsSharedConstant() {
        val card = plain.decodeFromString(Card.serializer(), cardJson(status = "published"))
        assertSame(CardStatus.PUBLISHED, card.status)
        assertTrue(card.status.isKnown)
        val matched = when (card.status) {
            CardStatus.PUBLISHED -> "published"
            else -> "other"
        }
        assertEquals("published", matched)
        assertEquals("published", reencoded(Card.serializer(), card)["status"]!!.jsonPrimitive.content)
    }

    @Test
    fun unknownValuesInEveryModeledEnumMemberKeepTheirRawString() {
        val user = plain.decodeFromString(User.serializer(), userJson("guest"))
        assertEquals(UserRole("guest"), user.role)
        assertFalse(user.role.isKnown)
        assertEquals("guest", reencoded(User.serializer(), user)["role"]!!.jsonPrimitive.content)

        val access = plain.decodeFromString(
            BoardAccessUser.serializer(),
            userJson("member").trimEnd().dropLast(1) + """, "has_access": true, "involvement": "obsessed"}""",
        )
        assertSame(UserRole.MEMBER, access.role)
        val involvement = access.involvement!!
        assertEquals("obsessed", involvement.value)
        assertFalse(involvement.isKnown)
        assertEquals("obsessed", reencoded(BoardAccessUser.serializer(), access)["involvement"]!!.jsonPrimitive.content)

        val export = plain.decodeFromString(DataExport.serializer(), """{"id": "e1", "status": "expired", "created_at": "2026-02-01T12:00:00.000Z"}""")
        assertEquals("expired", export.status.value)
        assertFalse(export.status.isKnown)
        assertEquals("expired", reencoded(DataExport.serializer(), export)["status"]!!.jsonPrimitive.content)

        val delivery = plain.decodeFromString(
            WebhookDelivery.serializer(),
            """{"id": "d1", "state": "throttled", "created_at": "2026-02-01T12:00:00Z", "updated_at": "2026-02-01T12:00:01Z"}""",
        )
        assertEquals("throttled", delivery.state.value)
        assertFalse(delivery.state.isKnown)
        assertEquals("throttled", reencoded(WebhookDelivery.serializer(), delivery)["state"]!!.jsonPrimitive.content)
    }

    /** Every known value of all seven open enums: decodes to its own constant, re-encodes unchanged. */
    @Test
    fun everyKnownValueRoundTrips() {
        fun <T : Any> check(name: String, serializer: KSerializer<T>, entries: List<T>, raw: (T) -> String, isKnown: (T) -> Boolean) {
            assertTrue(entries.isNotEmpty(), "$name has no entries")
            assertEquals(entries.size, entries.map(raw).toSet().size, "$name: two constants share a value")
            for (entry in entries) {
                val wire = "\"" + raw(entry) + "\""
                val decoded = plain.decodeFromString(serializer, wire)
                assertSame(entry, decoded, "$name " + raw(entry))
                assertTrue(isKnown(decoded), "$name " + raw(entry))
                assertEquals(wire, plain.encodeToString(serializer, decoded))
            }
            val unknown = plain.decodeFromString(serializer, "\"zz_not_a_value\"")
            assertFalse(isKnown(unknown), name)
            assertEquals("\"zz_not_a_value\"", plain.encodeToString(serializer, unknown))
        }
        check("AccessTokenPermission", AccessTokenPermission.serializer(), AccessTokenPermission.entries, { it.value }, { it.isKnown })
        check("BoardInvolvement", BoardInvolvement.serializer(), BoardInvolvement.entries, { it.value }, { it.isKnown })
        check("BundleEmailFrequency", BundleEmailFrequency.serializer(), BundleEmailFrequency.entries, { it.value }, { it.isKnown })
        check("CardStatus", CardStatus.serializer(), CardStatus.entries, { it.value }, { it.isKnown })
        check("ExportStatus", ExportStatus.serializer(), ExportStatus.entries, { it.value }, { it.isKnown })
        check("UserRole", UserRole.serializer(), UserRole.entries, { it.value }, { it.isKnown })
        check("WebhookDeliveryState", WebhookDeliveryState.serializer(), WebhookDeliveryState.entries, { it.value }, { it.isKnown })
    }

    @Test
    fun ofAndInvokeHandBackTheSharedConstantAndKeepAnyOtherString() {
        assertSame(CardStatus.DRAFTED, CardStatus.of("drafted"))
        assertSame(CardStatus.DRAFTED, CardStatus("drafted"))
        val a = UserRole.of("guest")
        val b = UserRole("guest")
        assertNotSame(a, b)
        assertEquals(a, b)
        assertEquals(a.hashCode(), b.hashCode())
        assertFalse(a == UserRole.MEMBER)
        // Case matters: the wire value is the identity.
        assertFalse(CardStatus("Published").isKnown)
    }

    // -- Instants --

    @Test
    fun instantsDecodeWithAndWithoutAFractionAndWithZOrAnOffset() {
        val card = plain.decodeFromString(Card.serializer(), cardJson())
        assertEquals(Instant.parse("2026-03-25T03:30:00.123Z"), card.createdAt)
        assertEquals(Instant.parse("2026-03-25T15:11:04Z"), card.lastActiveAt)
        assertEquals(123_000_000, card.createdAt.nanosecondsOfSecond)
        assertEquals(0, card.lastActiveAt!!.nanosecondsOfSecond)

        val negative = plain.decodeFromString(Card.serializer(), cardJson(createdAt = "2026-03-25T09:00:00-07:00"))
        assertEquals(Instant.parse("2026-03-25T16:00:00Z"), negative.createdAt)
        val micros = plain.decodeFromString(Card.serializer(), cardJson(createdAt = "2026-03-25T09:00:00.123456Z"))
        assertEquals(123_456_000, micros.createdAt.nanosecondsOfSecond)
    }

    @Test
    fun instantsReencodeAsTheSameMomentInUtc() {
        val card = plain.decodeFromString(Card.serializer(), cardJson())
        val out = reencoded(Card.serializer(), card)
        assertEquals("2026-03-25T03:30:00.123Z", out["created_at"]!!.jsonPrimitive.content)
        assertEquals("2026-03-25T15:11:04Z", out["last_active_at"]!!.jsonPrimitive.content)
        assertEquals(card, plain.decodeFromString(Card.serializer(), plain.encodeToString(Card.serializer(), card)))
    }

    @Test
    fun anOptionalInstantMayBeNullOrAbsent() {
        val base = """{"id": "n1", "unread_count": 1, "read": false, "created_at": "2026-01-01T00:00:00Z",
            "source_type": "Event", "url": "https://fizzy.do/999/notifications/n1", "creator": ${userJson("owner")}"""
        assertNull(plain.decodeFromString(Notification.serializer(), "$base}").readAt)
        assertNull(plain.decodeFromString(Notification.serializer(), "$base, \"read_at\": null}").readAt)
        val read = plain.decodeFromString(Notification.serializer(), "$base, \"read_at\": \"2026-01-02T00:00:00.5+01:00\"}")
        assertEquals(Instant.parse("2026-01-01T23:00:00.5Z"), read.readAt)
        val absent = plain.decodeFromString(Notification.serializer(), "$base}")
        assertEquals(JsonNull, withDefaults.encodeToJsonElement(Notification.serializer(), absent).jsonObject["read_at"])
    }

    @Test
    fun anAccessTokenKeepsAnUnknownPermission() {
        val token = plain.decodeFromString(
            AccessToken.serializer(),
            """{"id": "t1", "description": "CI", "permission": "admin", "created_at": "2026-01-01T00:00:00Z"}""",
        )
        assertEquals("admin", token.permission.value)
        assertFalse(token.permission.isKnown)
        assertNull(token.token)
        assertEquals("admin", reencoded(AccessToken.serializer(), token)["permission"]!!.jsonPrimitive.content)
    }

    // -- Through the client --

    private fun clientAnswering(body: String) = FizzyClient {
        accessToken("test-token")
        baseUrl = "https://fizzy.do"
        engine = MockEngine { respond(body, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json")) }
        enableRetry = false
    }

    @Test
    fun anAccountExportReadIsTypedAndKeepsAnUnknownStatus() = runTest {
        val client = clientAnswering("""{"id": "e1", "status": "expired", "created_at": "2026-02-01T12:00:00.000Z"}""")
        val export = client.forAccount("999").miscellaneous.accountExport("e1")
        assertEquals(ExportStatus("expired"), export.status)
        assertFalse(export.status.isKnown)
        assertEquals(Instant.parse("2026-02-01T12:00:00Z"), export.createdAt)
        client.close()
    }

    @Test
    fun theNotificationSettingsReadIsTypedAndKeepsAnUnknownFrequency() = runTest {
        val client = clientAnswering("""{"bundle_email_frequency": "monthly"}""")
        val settings = client.forAccount("999").miscellaneous.notificationSettings()
        assertEquals("monthly", settings.bundleEmailFrequency.value)
        assertFalse(settings.bundleEmailFrequency.isKnown)
        client.close()
    }

    @Test
    fun aCardReadDecodesAnUnknownStatusAndTypedInstants() = runTest {
        val client = FizzyClient {
            accessToken("test-token")
            baseUrl = "https://fizzy.do"
            engine = MockEngine { respond(cardJson(status = "archived"), HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json")) }
            enableRetry = false
        }
        val card = client.forAccount("999").cards.get(7L)
        assertEquals(CardStatus("archived"), card.status)
        assertEquals(Instant.parse("2026-03-25T03:30:00.123Z"), card.createdAt)
        client.close()
    }
}
