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
 * A webhook delivery's progress. Values from fizzy
 * app/models/webhook/delivery.rb (`enum :state`).
 * Open: Fizzy can add a value. A value this SDK does not list still decodes,
 * keeps its exact string, and is sent back unchanged.
 *
 * An open enum: the wire value is kept as [value], so a value this SDK
 * version does not know decodes without failing and re-encodes unchanged.
 * The known values are the companion constants, listed in [entries]; test
 * with == (or when, with an else branch), and [isKnown] says whether the
 * value is one of them. `WebhookDeliveryState("x")` (Kotlin) or `WebhookDeliveryState.of("x")`
 * (Java) gives the constant for a known value and keeps any other string,
 * to send a value the SDK does not list yet.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable(with = WebhookDeliveryState.Serializer::class)
class WebhookDeliveryState private constructor(val value: String) {
    /** Whether [value] is one of the values this SDK version knows ([entries]). */
    val isKnown: Boolean get() = this in entries

    override fun equals(other: Any?): Boolean = other is WebhookDeliveryState && other.value == value

    override fun hashCode(): Int = value.hashCode()

    /** The raw wire value. */
    override fun toString(): String = value

    companion object {
        /** "pending" */
        @JvmField
        val PENDING: WebhookDeliveryState = WebhookDeliveryState("pending")

        /** "in_progress" */
        @JvmField
        val IN_PROGRESS: WebhookDeliveryState = WebhookDeliveryState("in_progress")

        /** "completed" */
        @JvmField
        val COMPLETED: WebhookDeliveryState = WebhookDeliveryState("completed")

        /** "errored" */
        @JvmField
        val ERRORED: WebhookDeliveryState = WebhookDeliveryState("errored")

        /** Every value this SDK version knows, in spec order. */
        @JvmField
        val entries: List<WebhookDeliveryState> = listOf(
            PENDING,
            IN_PROGRESS,
            COMPLETED,
            ERRORED
        )

        /** The constant for a known [value], or [value] kept as an unknown one. */
        @JvmStatic
        fun of(value: String): WebhookDeliveryState = entries.firstOrNull { it.value == value } ?: WebhookDeliveryState(value)

        /** Kotlin spelling of [of]: `WebhookDeliveryState("x")`. */
        operator fun invoke(value: String): WebhookDeliveryState = of(value)
    }

    /** Serializes as the raw string; decodes through [of], so nothing fails. */
    object Serializer : KSerializer<WebhookDeliveryState> {
        override val descriptor: SerialDescriptor =
            PrimitiveSerialDescriptor("com.basecamp.fizzy.generated.models.WebhookDeliveryState", PrimitiveKind.STRING)

        override fun serialize(encoder: Encoder, value: WebhookDeliveryState) = encoder.encodeString(value.value)

        override fun deserialize(decoder: Decoder): WebhookDeliveryState = of(decoder.decodeString())
    }
}
