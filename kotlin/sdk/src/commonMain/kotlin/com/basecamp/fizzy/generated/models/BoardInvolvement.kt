package com.basecamp.fizzy.generated.models

import kotlin.jvm.JvmField
import kotlin.jvm.JvmStatic
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder

/**
 * How a user follows a board they can access. Values from fizzy
 * app/models/access.rb (`enum :involvement`).
 * Open: Fizzy can add a value. A value this SDK does not list still decodes,
 * keeps its exact string, and is sent back unchanged.
 *
 * An open enum: the wire value is kept as [value], so a value this SDK
 * version does not know decodes without failing and re-encodes unchanged.
 * The known values are the companion constants, listed in [entries]; test
 * with == (or when, with an else branch), and [isKnown] says whether the
 * value is one of them. `BoardInvolvement("x")` (Kotlin) or `BoardInvolvement.of("x")`
 * (Java) gives the constant for a known value and keeps any other string,
 * to send a value the SDK does not list yet.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable(with = BoardInvolvement.Serializer::class)
class BoardInvolvement private constructor(val value: String) {
    /** Whether [value] is one of the values this SDK version knows ([entries]). */
    val isKnown: Boolean get() = this in entries

    override fun equals(other: Any?): Boolean = other is BoardInvolvement && other.value == value

    override fun hashCode(): Int = value.hashCode()

    /** The raw wire value. */
    override fun toString(): String = value

    companion object {
        /** "access_only" */
        @JvmField
        val ACCESS_ONLY: BoardInvolvement = BoardInvolvement("access_only")

        /** "watching" */
        @JvmField
        val WATCHING: BoardInvolvement = BoardInvolvement("watching")

        /** Every value this SDK version knows, in spec order. */
        @JvmField
        val entries: List<BoardInvolvement> = listOf(
            ACCESS_ONLY,
            WATCHING
        )

        /** The constant for a known [value], or [value] kept as an unknown one. */
        @JvmStatic
        fun of(value: String): BoardInvolvement = entries.firstOrNull { it.value == value } ?: BoardInvolvement(value)

        /** Kotlin spelling of [of]: `BoardInvolvement("x")`. */
        operator fun invoke(value: String): BoardInvolvement = of(value)
    }

    /** Serializes as the raw string; decodes through [of], so nothing fails. */
    object Serializer : KSerializer<BoardInvolvement> {
        override val descriptor: SerialDescriptor =
            PrimitiveSerialDescriptor("com.basecamp.fizzy.generated.models.BoardInvolvement", PrimitiveKind.STRING)

        override fun serialize(encoder: Encoder, value: BoardInvolvement) = encoder.encodeString(value.value)

        override fun deserialize(decoder: Decoder): BoardInvolvement = of(decoder.decodeString())
    }
}
