package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Identity surface as an interface, for injecting a test double.
 *
 * Depend on [IdentityApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface IdentityApi {
    /**
     * me operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun me(requestOptions: RequestOptions = RequestOptions.Default): Identity =
        throw NotImplementedError("IdentityApi.me is not faked: override it in your fake")

    /**
     * Sets the caller's time zone. The name isn't validated: one that ActiveSupport::TimeZone doesn't recognize is stored, succeeds with 204, and reads back as UTC.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun updateTimezone(body: UpdateMyTimezoneBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("IdentityApi.updateTimezone is not faked: override it in your fake")
}

/**
 * Service for Identity operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class IdentityService(client: AccountClient) : BaseService(client), IdentityApi {

    /**
     * me operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun me(requestOptions: RequestOptions): Identity {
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
    override suspend fun updateTimezone(body: UpdateMyTimezoneBody, requestOptions: RequestOptions): Unit {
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
