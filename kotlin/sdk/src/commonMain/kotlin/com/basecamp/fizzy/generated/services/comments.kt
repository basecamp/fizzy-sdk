package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * Service for Comments operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class CommentsService(client: AccountClient) : BaseService(client) {

    /**
     * list operation
     * @param cardNumber The card number
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(cardNumber: Long, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Comment> {
        val info = OperationInfo(
            service = "Comments",
            operation = "ListComments",
            resourceType = "comment",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/cards/${cardNumber}/comments.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Comment>>(body)
        }
    }

    /**
     * list operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param cardNumber The card number
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listPage(cardNumber: Long, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Comment> {
        val info = OperationInfo(
            service = "Comments",
            operation = "ListComments",
            resourceType = "comment",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return requestPage(info, continuation, accountUrl("/cards/${cardNumber}/comments.json"), requestOptions, {
            httpGet("/cards/${cardNumber}/comments.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Comment>>(body)
        }
    }

    /**
     * create operation
     * @param cardNumber The card number
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun create(cardNumber: Long, body: CreateCommentBody, requestOptions: RequestOptions = RequestOptions.Default): Comment {
        val info = OperationInfo(
            service = "Comments",
            operation = "CreateComment",
            resourceType = "comment",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPost("/cards/${cardNumber}/comments.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("body", kotlinx.serialization.json.JsonPrimitive(body.body))
                body.createdAt?.let { put("created_at", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Comment>(body)
        }
    }

    /**
     * get operation
     * @param cardNumber The card number
     * @param commentId The comment ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun get(cardNumber: Long, commentId: String, requestOptions: RequestOptions = RequestOptions.Default): Comment {
        val info = OperationInfo(
            service = "Comments",
            operation = "GetComment",
            resourceType = "comment",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpGet("/cards/${cardNumber}/comments/${commentId}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Comment>(body)
        }
    }

    /**
     * update operation
     * @param cardNumber The card number
     * @param commentId The comment ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun update(cardNumber: Long, commentId: String, body: UpdateCommentBody, requestOptions: RequestOptions = RequestOptions.Default): Comment {
        val info = OperationInfo(
            service = "Comments",
            operation = "UpdateComment",
            resourceType = "comment",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPatch("/cards/${cardNumber}/comments/${commentId}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("body", kotlinx.serialization.json.JsonPrimitive(body.body))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Comment>(body)
        }
    }

    /**
     * delete operation
     * @param cardNumber The card number
     * @param commentId The comment ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun delete(cardNumber: Long, commentId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit {
        val info = OperationInfo(
            service = "Comments",
            operation = "DeleteComment",
            resourceType = "comment",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${cardNumber}/comments/${commentId}", operationName = info.operation)
        }) { Unit }
    }
}
