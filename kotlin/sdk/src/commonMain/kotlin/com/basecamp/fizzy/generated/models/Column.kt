@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)

package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlin.time.Instant

/**
 * Column entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class Column(
    val id: String,
    val name: String,
    @SerialName("created_at") val createdAt: Instant,
    val color: Color? = null,
    @SerialName("cards_url") val cardsUrl: String? = null
)
