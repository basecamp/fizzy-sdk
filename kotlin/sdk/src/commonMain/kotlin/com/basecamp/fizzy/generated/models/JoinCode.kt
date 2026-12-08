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
    @SerialName("usage_count") val usageCount: Int = 0,
    @SerialName("usage_limit") val usageLimit: Int = 0,
    val active: Boolean = false
)
