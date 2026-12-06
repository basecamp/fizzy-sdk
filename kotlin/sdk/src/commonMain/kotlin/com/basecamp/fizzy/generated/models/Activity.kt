@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)

package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlin.time.Instant

/**
 * Activity entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class Activity(
    val id: String,
    val action: String,
    @SerialName("created_at") val createdAt: Instant,
    val description: String,
    val particulars: ActivityParticulars,
    val url: String,
    @SerialName("eventable_type") val eventableType: String,
    val eventable: ActivityEventable,
    val board: Board,
    val creator: User
)
