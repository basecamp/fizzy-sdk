package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * Service for Steps operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class StepsService(client: AccountClient) : BaseService(client) {

    /**
     * list operation
     * @param cardNumber The card number
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): List<Step> {
        val info = OperationInfo(
            service = "Steps",
            operation = "ListSteps",
            resourceType = "step",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpGet("/cards/${cardNumber}/steps.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Step>>(body)
        }
    }

    /**
     * create operation
     * @param cardNumber The card number
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun create(cardNumber: Long, body: CreateStepBody, requestOptions: RequestOptions = RequestOptions.Default): Step {
        val info = OperationInfo(
            service = "Steps",
            operation = "CreateStep",
            resourceType = "step",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPost("/cards/${cardNumber}/steps.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("content", kotlinx.serialization.json.JsonPrimitive(body.content))
                body.completed?.let { put("completed", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Step>(body)
        }
    }

    /**
     * get operation
     * @param cardNumber The card number
     * @param stepId The step ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun get(cardNumber: Long, stepId: String, requestOptions: RequestOptions = RequestOptions.Default): Step {
        val info = OperationInfo(
            service = "Steps",
            operation = "GetStep",
            resourceType = "step",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpGet("/cards/${cardNumber}/steps/${stepId}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Step>(body)
        }
    }

    /**
     * Updates a step. Send at least one of content or completed: the controller expects a `step` object, so an empty body is a 400.
     * @param cardNumber The card number
     * @param stepId The step ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun update(cardNumber: Long, stepId: String, body: UpdateStepBody, requestOptions: RequestOptions = RequestOptions.Default): Step {
        val info = OperationInfo(
            service = "Steps",
            operation = "UpdateStep",
            resourceType = "step",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPatch("/cards/${cardNumber}/steps/${stepId}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                body.content?.let { put("content", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.completed?.let { put("completed", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Step>(body)
        }
    }

    /**
     * delete operation
     * @param cardNumber The card number
     * @param stepId The step ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun delete(cardNumber: Long, stepId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit {
        val info = OperationInfo(
            service = "Steps",
            operation = "DeleteStep",
            resourceType = "step",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${cardNumber}/steps/${stepId}", operationName = info.operation)
        }) { Unit }
    }
}
