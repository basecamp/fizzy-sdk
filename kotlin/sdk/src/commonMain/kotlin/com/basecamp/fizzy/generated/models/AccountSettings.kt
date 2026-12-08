@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)

package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlin.time.Instant

/**
 * AccountSettings entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class AccountSettings(
    val id: String,
    val name: String,
    @SerialName("cards_count") val cardsCount: Long,
    @SerialName("created_at") val createdAt: Instant,
    @SerialName("auto_postpone_period_in_days") val autoPostponePeriodInDays: Int = 0
)
