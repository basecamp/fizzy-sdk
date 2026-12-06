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
 * An export's progress. Values from fizzy app/models/export.rb
 * (`enum :status`), shared by Account::Export and User::DataExport.
 * Open: Fizzy can add a value. A value this SDK does not list still decodes,
 * keeps its exact string, and is sent back unchanged.
 *
 * An open enum: the wire value is kept as [value], so a value this SDK
 * version does not know decodes without failing and re-encodes unchanged.
 * The known values are the companion constants, listed in [entries]; test
 * with == (or when, with an else branch), and [isKnown] says whether the
 * value is one of them. `ExportStatus("x")` (Kotlin) or `ExportStatus.of("x")`
 * (Java) gives the constant for a known value and keeps any other string,
 * to send a value the SDK does not list yet.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable(with = ExportStatus.Serializer::class)
class ExportStatus private constructor(val value: String) {
    /** Whether [value] is one of the values this SDK version knows ([entries]). */
    val isKnown: Boolean get() = this in entries

    override fun equals(other: Any?): Boolean = other is ExportStatus && other.value == value

    override fun hashCode(): Int = value.hashCode()

    /** The raw wire value. */
    override fun toString(): String = value

    companion object {
        /** "pending" */
        @JvmField
        val PENDING: ExportStatus = ExportStatus("pending")

        /** "processing" */
        @JvmField
        val PROCESSING: ExportStatus = ExportStatus("processing")

        /** "completed" */
        @JvmField
        val COMPLETED: ExportStatus = ExportStatus("completed")

        /** "failed" */
        @JvmField
        val FAILED: ExportStatus = ExportStatus("failed")

        /** Every value this SDK version knows, in spec order. */
        @JvmField
        val entries: List<ExportStatus> = listOf(
            PENDING,
            PROCESSING,
            COMPLETED,
            FAILED
        )

        /** The constant for a known [value], or [value] kept as an unknown one. */
        @JvmStatic
        fun of(value: String): ExportStatus = entries.firstOrNull { it.value == value } ?: ExportStatus(value)

        /** Kotlin spelling of [of]: `ExportStatus("x")`. */
        operator fun invoke(value: String): ExportStatus = of(value)
    }

    /** Serializes as the raw string; decodes through [of], so nothing fails. */
    object Serializer : KSerializer<ExportStatus> {
        override val descriptor: SerialDescriptor =
            PrimitiveSerialDescriptor("com.basecamp.fizzy.generated.models.ExportStatus", PrimitiveKind.STRING)

        override fun serialize(encoder: Encoder, value: ExportStatus) = encoder.encodeString(value.value)

        override fun deserialize(decoder: Decoder): ExportStatus = of(decoder.decodeString())
    }
}
