package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/**
 * PendingAuthentication entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class PendingAuthentication(
    @SerialName("pending_authentication_token") val pendingAuthenticationToken: String
) {
    /** Renders every redacted member as [REDACTED]. */
    override fun toString(): String =
        "PendingAuthentication(pendingAuthenticationToken=${if (pendingAuthenticationToken.isEmpty()) pendingAuthenticationToken else "[REDACTED]"})"
}
