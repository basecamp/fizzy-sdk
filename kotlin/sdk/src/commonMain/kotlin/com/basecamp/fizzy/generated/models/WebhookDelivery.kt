@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)

package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlin.time.Instant

/**
 * WebhookDelivery entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class WebhookDelivery(
    val id: String,
    val state: WebhookDeliveryState,
    @SerialName("created_at") val createdAt: Instant,
    @SerialName("updated_at") val updatedAt: Instant,
    val request: WebhookDeliveryRequest? = null,
    val response: WebhookDeliveryResponse? = null,
    val event: WebhookDeliveryEvent? = null
)
