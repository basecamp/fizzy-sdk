package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Comments surface as an interface, for injecting a test double.
 *
 * Depend on [CommentsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface CommentsApi {
    /**
     * list operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(cardNumber: Long, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Comment> =
        throw NotImplementedError("CommentsApi.list is not faked: override it in your fake")

    /**
     * list operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listPage(cardNumber: Long, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Comment> =
        throw NotImplementedError("CommentsApi.listPage is not faked: override it in your fake")

    /**
     * create operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun create(cardNumber: Long, body: CreateCommentBody, requestOptions: RequestOptions = RequestOptions.Default): Comment =
        throw NotImplementedError("CommentsApi.create is not faked: override it in your fake")

    /**
     * get operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun get(cardNumber: Long, commentId: String, requestOptions: RequestOptions = RequestOptions.Default): Comment =
        throw NotImplementedError("CommentsApi.get is not faked: override it in your fake")

    /**
     * update operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun update(cardNumber: Long, commentId: String, body: UpdateCommentBody, requestOptions: RequestOptions = RequestOptions.Default): Comment =
        throw NotImplementedError("CommentsApi.update is not faked: override it in your fake")

    /**
     * delete operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun delete(cardNumber: Long, commentId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CommentsApi.delete is not faked: override it in your fake")
}

/**
 * Service for Comments operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class CommentsService(client: AccountClient) : BaseService(client), CommentsApi {

    /**
     * list operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun list(cardNumber: Long, options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Comment> {
        val info = OperationInfo(
            service = "Comments",
            operation = "ListComments",
            resourceType = "comment",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/cards/${pathParam(cardNumber)}/comments.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Comment>>(body)
        }
    }

    /**
     * list operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listPage(cardNumber: Long, continuation: String?, requestOptions: RequestOptions): Page<Comment> {
        val info = OperationInfo(
            service = "Comments",
            operation = "ListComments",
            resourceType = "comment",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return requestPage(info, continuation, accountUrl("/cards/${pathParam(cardNumber)}/comments.json"), requestOptions, {
            httpGet("/cards/${pathParam(cardNumber)}/comments.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Comment>>(body)
        }
    }

    /**
     * create operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun create(cardNumber: Long, body: CreateCommentBody, requestOptions: RequestOptions): Comment {
        val info = OperationInfo(
            service = "Comments",
            operation = "CreateComment",
            resourceType = "comment",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/comments.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("body", kotlinx.serialization.json.JsonPrimitive(body.body))
                body.createdAt?.let { put("created_at", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Comment>(body)
        }
    }

    /**
     * get operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun get(cardNumber: Long, commentId: String, requestOptions: RequestOptions): Comment {
        val info = OperationInfo(
            service = "Comments",
            operation = "GetComment",
            resourceType = "comment",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpGet("/cards/${pathParam(cardNumber)}/comments/${pathParam(commentId)}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Comment>(body)
        }
    }

    /**
     * update operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun update(cardNumber: Long, commentId: String, body: UpdateCommentBody, requestOptions: RequestOptions): Comment {
        val info = OperationInfo(
            service = "Comments",
            operation = "UpdateComment",
            resourceType = "comment",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPatch("/cards/${pathParam(cardNumber)}/comments/${pathParam(commentId)}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("body", kotlinx.serialization.json.JsonPrimitive(body.body))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Comment>(body)
        }
    }

    /**
     * delete operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun delete(cardNumber: Long, commentId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Comments",
            operation = "DeleteComment",
            resourceType = "comment",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/comments/${pathParam(commentId)}", operationName = info.operation)
        }) { Unit }
    }
}
