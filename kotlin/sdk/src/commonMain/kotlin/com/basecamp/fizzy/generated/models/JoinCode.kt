package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/**
 * JoinCode entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class JoinCode(
    val code: String,
    val url: String,
    @SerialName("usage_count") val usageCount: Long = 0L,
    @SerialName("usage_limit") val usageLimit: Long = 0L,
    val active: Boolean = false
)
