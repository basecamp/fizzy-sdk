package com.basecamp.fizzy.generated.models

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/**
 * NotificationSettings entity from the Fizzy API.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
@Serializable
data class NotificationSettings(
    @SerialName("bundle_email_frequency") val bundleEmailFrequency: BundleEmailFrequency
)
