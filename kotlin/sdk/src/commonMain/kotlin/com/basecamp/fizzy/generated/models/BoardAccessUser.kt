@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)

package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlin.time.Instant

/**
 * BoardAccessUser entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class BoardAccessUser(
    val id: String,
    val name: String,
    val role: UserRole,
    val active: Boolean,
    @SerialName("email_address") val emailAddress: String,
    @SerialName("created_at") val createdAt: Instant,
    val url: String,
    @SerialName("has_access") val hasAccess: Boolean,
    @SerialName("avatar_url") val avatarUrl: String? = null,
    val involvement: BoardInvolvement? = null
)
