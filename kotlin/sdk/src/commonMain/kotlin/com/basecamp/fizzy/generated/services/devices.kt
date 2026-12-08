package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Devices surface as an interface, for injecting a test double.
 *
 * Depend on [DevicesApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface DevicesApi {
    /**
     * register operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun register(body: RegisterDeviceBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("DevicesApi.register is not faked: override it in your fake")

    /**
     * unregister operation
     * @param deviceToken The device token
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun unregister(deviceToken: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("DevicesApi.unregister is not faked: override it in your fake")
}

/**
 * Service for Devices operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class DevicesService(client: AccountClient) : BaseService(client), DevicesApi {

    /**
     * register operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun register(body: RegisterDeviceBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Devices",
            operation = "RegisterDevice",
            resourceType = "device",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpPost("/devices", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("token", kotlinx.serialization.json.JsonPrimitive(body.token))
                put("platform", kotlinx.serialization.json.JsonPrimitive(body.platform))
                body.name?.let { put("name", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * unregister operation
     * @param deviceToken The device token
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun unregister(deviceToken: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Devices",
            operation = "UnregisterDevice",
            resourceType = "device",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpDelete("/devices/${pathParam(deviceToken)}", operationName = info.operation)
        }) { Unit }
    }
}
