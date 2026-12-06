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
 * A user's role in the account. Values from fizzy app/models/user/role.rb
 * (`enum :role`).
 * Open: Fizzy can add a value. A value this SDK does not list still decodes,
 * keeps its exact string, and is sent back unchanged.
 *
 * An open enum: the wire value is kept as [value], so a value this SDK
 * version does not know decodes without failing and re-encodes unchanged.
 * The known values are the companion constants, listed in [entries]; test
 * with == (or when, with an else branch), and [isKnown] says whether the
 * value is one of them. `UserRole("x")` (Kotlin) or `UserRole.of("x")`
 * (Java) gives the constant for a known value and keeps any other string,
 * to send a value the SDK does not list yet.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable(with = UserRole.Serializer::class)
class UserRole private constructor(val value: String) {
    /** Whether [value] is one of the values this SDK version knows ([entries]). */
    val isKnown: Boolean get() = this in entries

    override fun equals(other: Any?): Boolean = other is UserRole && other.value == value

    override fun hashCode(): Int = value.hashCode()

    /** The raw wire value. */
    override fun toString(): String = value

    companion object {
        /** "owner" */
        @JvmField
        val OWNER: UserRole = UserRole("owner")

        /** "admin" */
        @JvmField
        val ADMIN: UserRole = UserRole("admin")

        /** "member" */
        @JvmField
        val MEMBER: UserRole = UserRole("member")

        /** "system" */
        @JvmField
        val SYSTEM: UserRole = UserRole("system")

        /** Every value this SDK version knows, in spec order. */
        @JvmField
        val entries: List<UserRole> = listOf(
            OWNER,
            ADMIN,
            MEMBER,
            SYSTEM
        )

        /** The constant for a known [value], or [value] kept as an unknown one. */
        @JvmStatic
        fun of(value: String): UserRole = entries.firstOrNull { it.value == value } ?: UserRole(value)

        /** Kotlin spelling of [of]: `UserRole("x")`. */
        operator fun invoke(value: String): UserRole = of(value)
    }

    /** Serializes as the raw string; decodes through [of], so nothing fails. */
    object Serializer : KSerializer<UserRole> {
        override val descriptor: SerialDescriptor =
            PrimitiveSerialDescriptor("com.basecamp.fizzy.generated.models.UserRole", PrimitiveKind.STRING)

        override fun serialize(encoder: Encoder, value: UserRole) = encoder.encodeString(value.value)

        override fun deserialize(decoder: Decoder): UserRole = of(decoder.decodeString())
    }
}
