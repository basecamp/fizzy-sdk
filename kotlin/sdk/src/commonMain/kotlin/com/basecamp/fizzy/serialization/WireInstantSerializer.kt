package com.basecamp.fizzy.serialization

import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerializationException
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlin.time.Instant

/**
 * The serializer every `format: date-time` member uses: the stdlib's [Instant],
 * read with [Instant.parseOrNull] and written with [Instant.toString], exactly
 * as the stdlib's own serializer does, except for how a malformed value fails.
 *
 * The stdlib's serializer calls [Instant.parse], which throws
 * `InstantFormatException`, an [IllegalArgumentException]. BaseService maps
 * only [SerializationException] to [com.basecamp.fizzy.FizzyException.Api], on
 * purpose (mapping IllegalArgumentException would swallow every `require()`
 * in reach), so a 2xx body with a bad date-time would escape as a raw
 * IllegalArgumentException. This one fails the way every other decode
 * failure does.
 *
 * Generated models apply it with `@file:UseSerializers`; a hand-written
 * `@Serializable` class with an [Instant] member must do the same.
 */
object WireInstantSerializer : KSerializer<Instant> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("com.basecamp.fizzy.serialization.WireInstant", PrimitiveKind.STRING)

    override fun deserialize(decoder: Decoder): Instant {
        val text = decoder.decodeString()
        return Instant.parseOrNull(text)
            ?: throw SerializationException("Expected an RFC 3339 date-time, got \"$text\"")
    }

    override fun serialize(encoder: Encoder, value: Instant) {
        encoder.encodeString(value.toString())
    }
}
