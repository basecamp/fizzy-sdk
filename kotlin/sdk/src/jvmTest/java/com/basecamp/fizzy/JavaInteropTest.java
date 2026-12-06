package com.basecamp.fizzy;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.basecamp.fizzy.generated.models.Card;
import com.basecamp.fizzy.generated.models.CardStatus;
import com.basecamp.fizzy.generated.models.User;
import com.basecamp.fizzy.generated.models.UserRole;
import java.time.Instant;
import kotlinx.serialization.json.Json;
import org.junit.jupiter.api.Test;

/**
 * The published JVM artifact is called from Java too. This file compiles only
 * while a model's open-enum getter keeps its plain JVM name (getStatus, not
 * the getStatus-xxxx a value class would give it) and the known values are
 * static fields, so it is the guard against the enums becoming @JvmInline
 * value classes.
 */
class JavaInteropTest {
    private static final String CARD = "{\"id\":\"c1\",\"number\":7,\"title\":\"T\",\"status\":\"published\","
        + "\"has_attachments\":false,\"closed\":false,\"postponed\":false,\"golden\":false,"
        + "\"created_at\":\"2026-03-25T09:00:00.123+05:30\",\"url\":\"https://fizzy.do/999/cards/7\","
        + "\"creator\":{\"id\":\"u1\",\"name\":\"J\",\"role\":\"guest\",\"active\":true,"
        + "\"email_address\":\"j@example.com\",\"created_at\":\"2026-01-01T00:00:00Z\",\"url\":\"https://fizzy.do/999/users/u1\"}}";

    @Test
    void readsOpenEnumGettersConstantsAndInstantsFromJava() {
        Json json = Json.Default;
        Card card = json.decodeFromString(Card.Companion.serializer(), CARD);

        CardStatus status = card.getStatus();
        assertSame(CardStatus.PUBLISHED, status);
        assertTrue(status.isKnown());
        assertEquals("published", status.getValue());

        User creator = card.getCreator();
        UserRole role = creator.getRole();
        assertFalse(role.isKnown());
        assertEquals("guest", role.getValue());

        // kotlin.time.Instant from Java: the same moment java.time names, in UTC.
        assertEquals(Instant.parse("2026-03-25T03:30:00.123Z").toString(), card.getCreatedAt().toString());
    }

    @Test
    void buildsValuesFromJava() {
        assertSame(CardStatus.DRAFTED, CardStatus.of("drafted"));
        UserRole unknown = UserRole.of("guest");
        assertFalse(unknown.isKnown());
        assertEquals(unknown, UserRole.of("guest"));
        assertTrue(UserRole.entries.contains(UserRole.ADMIN));
    }
}
