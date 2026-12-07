package com.basecamp.fizzy

import com.basecamp.fizzy.generated.models.Card
import kotlinx.serialization.json.Json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.time.toJavaInstant
import kotlin.time.toKotlinInstant

/** A model's kotlin.time.Instant converts to and from java.time.Instant on the JVM, with no date library. */
class JavaTimeInteropTest {
    @Test
    fun anInstantMemberConvertsToJavaTime() {
        val card = Json.decodeFromString(Card.serializer(), """{
            "id": "c1", "number": 7, "title": "T", "status": "published",
            "has_attachments": false, "closed": false, "postponed": false, "golden": false,
            "created_at": "2026-03-25T09:00:00.123+05:30", "url": "https://fizzy.do/999/cards/7"
        }""")
        val javaInstant: java.time.Instant = card.createdAt.toJavaInstant()
        assertEquals(java.time.Instant.parse("2026-03-25T03:30:00.123Z"), javaInstant)
        assertEquals(card.createdAt, javaInstant.toKotlinInstant())
    }
}
