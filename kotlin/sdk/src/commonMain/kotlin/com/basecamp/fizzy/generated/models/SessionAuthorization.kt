package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/**
 * SessionAuthorization entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class SessionAuthorization(
    @SerialName("session_token") val sessionToken: String,
    @SerialName("requires_signup_completion") val requiresSignupCompletion: Boolean
) {
    /** Renders every redacted member as [REDACTED]. */
    override fun toString(): String =
        "SessionAuthorization(sessionToken=${if (sessionToken.isEmpty()) sessionToken else "[REDACTED]"}, requiresSignupCompletion=${requiresSignupCompletion})"
}
