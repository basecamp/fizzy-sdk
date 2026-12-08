package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Steps surface as an interface, for injecting a test double.
 *
 * Depend on [StepsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface StepsApi {
    /**
     * list operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): List<Step> =
        throw NotImplementedError("StepsApi.list is not faked: override it in your fake")

    /**
     * create operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun create(cardNumber: Long, body: CreateStepBody, requestOptions: RequestOptions = RequestOptions.Default): Step =
        throw NotImplementedError("StepsApi.create is not faked: override it in your fake")

    /**
     * get operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param stepId The step ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun get(cardNumber: Long, stepId: String, requestOptions: RequestOptions = RequestOptions.Default): Step =
        throw NotImplementedError("StepsApi.get is not faked: override it in your fake")

    /**
     * Updates a step. Send at least one of content or completed: an empty body is a 400.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param stepId The step ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun update(cardNumber: Long, stepId: String, body: UpdateStepBody, requestOptions: RequestOptions = RequestOptions.Default): Step =
        throw NotImplementedError("StepsApi.update is not faked: override it in your fake")

    /**
     * delete operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param stepId The step ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun delete(cardNumber: Long, stepId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("StepsApi.delete is not faked: override it in your fake")
}

/**
 * Service for Steps operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class StepsService(client: AccountClient) : BaseService(client), StepsApi {

    /**
     * list operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun list(cardNumber: Long, requestOptions: RequestOptions): List<Step> {
        val info = OperationInfo(
            service = "Steps",
            operation = "ListSteps",
            resourceType = "step",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpGet("/cards/${pathParam(cardNumber)}/steps.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Step>>(body)
        }
    }

    /**
     * create operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun create(cardNumber: Long, body: CreateStepBody, requestOptions: RequestOptions): Step {
        val info = OperationInfo(
            service = "Steps",
            operation = "CreateStep",
            resourceType = "step",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/steps.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("content", kotlinx.serialization.json.JsonPrimitive(body.content))
                body.completed?.let { put("completed", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Step>(body)
        }
    }

    /**
     * get operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param stepId The step ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun get(cardNumber: Long, stepId: String, requestOptions: RequestOptions): Step {
        val info = OperationInfo(
            service = "Steps",
            operation = "GetStep",
            resourceType = "step",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpGet("/cards/${pathParam(cardNumber)}/steps/${pathParam(stepId)}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Step>(body)
        }
    }

    /**
     * Updates a step. Send at least one of content or completed: an empty body is a 400.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param stepId The step ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun update(cardNumber: Long, stepId: String, body: UpdateStepBody, requestOptions: RequestOptions): Step {
        val info = OperationInfo(
            service = "Steps",
            operation = "UpdateStep",
            resourceType = "step",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPatch("/cards/${pathParam(cardNumber)}/steps/${pathParam(stepId)}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                body.content?.let { put("content", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.completed?.let { put("completed", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Step>(body)
        }
    }

    /**
     * delete operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param stepId The step ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun delete(cardNumber: Long, stepId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Steps",
            operation = "DeleteStep",
            resourceType = "step",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/steps/${pathParam(stepId)}", operationName = info.operation)
        }) { Unit }
    }
}
