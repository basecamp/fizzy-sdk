package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Columns surface as an interface, for injecting a test double.
 *
 * Depend on [ColumnsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface ColumnsApi {
    /**
     * list operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(boardId: String, requestOptions: RequestOptions = RequestOptions.Default): List<Column> =
        throw NotImplementedError("ColumnsApi.list is not faked: override it in your fake")

    /**
     * create operation
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun create(boardId: String, body: CreateColumnBody, requestOptions: RequestOptions = RequestOptions.Default): Column =
        throw NotImplementedError("ColumnsApi.create is not faked: override it in your fake")

    /**
     * get operation
     * @param boardId The board ID
     * @param columnId The column ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun get(boardId: String, columnId: String, requestOptions: RequestOptions = RequestOptions.Default): Column =
        throw NotImplementedError("ColumnsApi.get is not faked: override it in your fake")

    /**
     * Updates a column. Send at least one of name or color: the controller expects a `column` object, so an empty body is a 400.
     * @param boardId The board ID
     * @param columnId The column ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun update(boardId: String, columnId: String, body: UpdateColumnBody, requestOptions: RequestOptions = RequestOptions.Default): Column =
        throw NotImplementedError("ColumnsApi.update is not faked: override it in your fake")

    /**
     * delete operation
     * @param boardId The board ID
     * @param columnId The column ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun delete(boardId: String, columnId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("ColumnsApi.delete is not faked: override it in your fake")
}

/**
 * Service for Columns operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class ColumnsService(client: AccountClient) : BaseService(client), ColumnsApi {

    /**
     * list operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun list(boardId: String, requestOptions: RequestOptions): List<Column> {
        val info = OperationInfo(
            service = "Columns",
            operation = "ListColumns",
            resourceType = "column",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Column>>(body)
        }
    }

    /**
     * create operation
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun create(boardId: String, body: CreateColumnBody, requestOptions: RequestOptions): Column {
        val info = OperationInfo(
            service = "Columns",
            operation = "CreateColumn",
            resourceType = "column",
            isMutation = true,
            boardId = boardId,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPost("/boards/${pathParam(boardId)}/columns.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("name", kotlinx.serialization.json.JsonPrimitive(body.name))
                body.color?.let { put("color", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Column>(body)
        }
    }

    /**
     * get operation
     * @param boardId The board ID
     * @param columnId The column ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun get(boardId: String, columnId: String, requestOptions: RequestOptions): Column {
        val info = OperationInfo(
            service = "Columns",
            operation = "GetColumn",
            resourceType = "column",
            isMutation = false,
            boardId = boardId,
            resourceId = columnId,
        )
        return request(info, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns/${pathParam(columnId)}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Column>(body)
        }
    }

    /**
     * Updates a column. Send at least one of name or color: the controller expects a `column` object, so an empty body is a 400.
     * @param boardId The board ID
     * @param columnId The column ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun update(boardId: String, columnId: String, body: UpdateColumnBody, requestOptions: RequestOptions): Column {
        val info = OperationInfo(
            service = "Columns",
            operation = "UpdateColumn",
            resourceType = "column",
            isMutation = true,
            boardId = boardId,
            resourceId = columnId,
        )
        return request(info, requestOptions, {
            httpPatch("/boards/${pathParam(boardId)}/columns/${pathParam(columnId)}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                body.name?.let { put("name", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.color?.let { put("color", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Column>(body)
        }
    }

    /**
     * delete operation
     * @param boardId The board ID
     * @param columnId The column ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun delete(boardId: String, columnId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Columns",
            operation = "DeleteColumn",
            resourceType = "column",
            isMutation = true,
            boardId = boardId,
            resourceId = columnId,
        )
        request(info, requestOptions, {
            httpDelete("/boards/${pathParam(boardId)}/columns/${pathParam(columnId)}", operationName = info.operation)
        }) { Unit }
    }
}
