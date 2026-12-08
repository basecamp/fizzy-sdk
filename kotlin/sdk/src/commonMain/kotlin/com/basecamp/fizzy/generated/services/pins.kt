package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Pins surface as an interface, for injecting a test double.
 *
 * Depend on [PinsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface PinsApi {
    /**
     * list operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(requestOptions: RequestOptions = RequestOptions.Default): List<Card> =
        throw NotImplementedError("PinsApi.list is not faked: override it in your fake")
}

/**
 * Service for Pins operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class PinsService(client: AccountClient) : BaseService(client), PinsApi {

    /**
     * list operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun list(requestOptions: RequestOptions): List<Card> {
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
