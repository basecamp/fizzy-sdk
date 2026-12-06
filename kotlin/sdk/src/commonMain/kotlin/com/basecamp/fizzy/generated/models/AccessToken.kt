@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)

package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlin.time.Instant

/**
 * AccessToken entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class AccessToken(
    val id: String,
    val description: String,
    val permission: AccessTokenPermission,
    @SerialName("created_at") val createdAt: Instant,
    val token: String? = null
)
