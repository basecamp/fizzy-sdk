package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * Service for Pins operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class PinsService(client: AccountClient) : BaseService(client) {

    /**
     * list operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(requestOptions: RequestOptions = RequestOptions.Default): List<Card> {
        val info = OperationInfo(
            service = "Pins",
            operation = "ListPins",
            resourceType = "pin",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpGet("/my/pins.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }
}
