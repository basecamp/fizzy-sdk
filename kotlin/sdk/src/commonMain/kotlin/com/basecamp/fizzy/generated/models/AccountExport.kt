@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)

package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlin.time.Instant

/**
 * AccountExport entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class AccountExport(
    val id: String,
    val status: ExportStatus,
    @SerialName("created_at") val createdAt: Instant,
    @SerialName("download_url") val downloadUrl: String? = null
)
