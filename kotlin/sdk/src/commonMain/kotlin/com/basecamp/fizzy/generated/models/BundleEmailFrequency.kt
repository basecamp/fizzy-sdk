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
 * How often notification emails are bundled. Values from fizzy
 * app/models/user/settings.rb (`enum :bundle_email_frequency`).
 * Open: Fizzy can add a value. A value this SDK does not list still decodes,
 * keeps its exact string, and is sent back unchanged.
 *
 * An open enum: the wire value is kept as [value], so a value this SDK
 * version does not know decodes without failing and re-encodes unchanged.
 * The known values are the companion constants, listed in [entries]; test
 * with == (or when, with an else branch), and [isKnown] says whether the
 * value is one of them. `BundleEmailFrequency("x")` (Kotlin) or `BundleEmailFrequency.of("x")`
 * (Java) gives the constant for a known value and keeps any other string,
 * to send a value the SDK does not list yet.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable(with = BundleEmailFrequency.Serializer::class)
class BundleEmailFrequency private constructor(val value: String) {
    /** Whether [value] is one of the values this SDK version knows ([entries]). */
    val isKnown: Boolean get() = this in entries

    override fun equals(other: Any?): Boolean = other is BundleEmailFrequency && other.value == value

    override fun hashCode(): Int = value.hashCode()

    /** The raw wire value. */
    override fun toString(): String = value

    companion object {
        /** "never" */
        @JvmField
        val NEVER: BundleEmailFrequency = BundleEmailFrequency("never")

        /** "every_few_hours" */
        @JvmField
        val EVERY_FEW_HOURS: BundleEmailFrequency = BundleEmailFrequency("every_few_hours")

        /** "daily" */
        @JvmField
        val DAILY: BundleEmailFrequency = BundleEmailFrequency("daily")

        /** "weekly" */
        @JvmField
        val WEEKLY: BundleEmailFrequency = BundleEmailFrequency("weekly")

        /** Every value this SDK version knows, in spec order. */
        @JvmField
        val entries: List<BundleEmailFrequency> = listOf(
            NEVER,
            EVERY_FEW_HOURS,
            DAILY,
            WEEKLY
        )

        /** The constant for a known [value], or [value] kept as an unknown one. */
        @JvmStatic
        fun of(value: String): BundleEmailFrequency = entries.firstOrNull { it.value == value } ?: BundleEmailFrequency(value)

        /** Kotlin spelling of [of]: `BundleEmailFrequency("x")`. */
        operator fun invoke(value: String): BundleEmailFrequency = of(value)
    }

    /** Serializes as the raw string; decodes through [of], so nothing fails. */
    object Serializer : KSerializer<BundleEmailFrequency> {
        override val descriptor: SerialDescriptor =
            PrimitiveSerialDescriptor("com.basecamp.fizzy.generated.models.BundleEmailFrequency", PrimitiveKind.STRING)

        override fun serialize(encoder: Encoder, value: BundleEmailFrequency) = encoder.encodeString(value.value)

        override fun deserialize(decoder: Decoder): BundleEmailFrequency = of(decoder.decodeString())
    }
}
