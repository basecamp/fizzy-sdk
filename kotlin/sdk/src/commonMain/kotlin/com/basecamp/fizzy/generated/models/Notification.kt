@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)

package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlin.time.Instant

/**
 * Notification entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class Notification(
    val id: String,
    @SerialName("unread_count") val unreadCount: Int,
    val read: Boolean,
    @SerialName("created_at") val createdAt: Instant,
    @SerialName("source_type") val sourceType: String,
    val creator: User,
    val url: String,
    @SerialName("read_at") val readAt: Instant? = null,
    val title: String? = null,
    val body: String? = null,
    val card: NotificationCard? = null
)
