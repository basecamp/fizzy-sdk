package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * Service for Identity operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class IdentityService(client: AccountClient) : BaseService(client) {

    /**
     * me operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun me(requestOptions: RequestOptions = RequestOptions.Default): Identity {
        val info = OperationInfo(
            service = "Identity",
            operation = "GetMyIdentity",
            resourceType = "my_identity",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpGetRoot("/my/identity.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Identity>(body)
        }
    }

    /**
     * Sets the caller's time zone. The name isn't validated: one that ActiveSupport::TimeZone doesn't recognize is stored, succeeds with 204, and reads back as UTC.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun updateTimezone(body: UpdateMyTimezoneBody, requestOptions: RequestOptions = RequestOptions.Default): Unit {
        val info = OperationInfo(
            service = "Identity",
            operation = "UpdateMyTimezone",
            resourceType = "my_timezone",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpPatch("/my/timezone.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("timezone_name", kotlinx.serialization.json.JsonPrimitive(body.timezoneName))
            }), operationName = info.operation)
        }) { Unit }
    }
}
