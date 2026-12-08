package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Boards surface as an interface, for injecting a test double.
 *
 * Depend on [BoardsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface BoardsApi {
    /**
     * list operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Board> =
        throw NotImplementedError("BoardsApi.list is not faked: override it in your fake")

    /**
     * list operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listPage(continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Board> =
        throw NotImplementedError("BoardsApi.listPage is not faked: override it in your fake")

    /**
     * create operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun create(body: CreateBoardBody, requestOptions: RequestOptions = RequestOptions.Default): Board =
        throw NotImplementedError("BoardsApi.create is not faked: override it in your fake")

    /**
     * get operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun get(boardId: String, requestOptions: RequestOptions = RequestOptions.Default): Board =
        throw NotImplementedError("BoardsApi.get is not faked: override it in your fake")

    /**
     * Updates a board. Send at least one of name, all_access, auto_postpone_period_in_days or public_description: a body without any of them (including one carrying only user_ids) is a 400.
     *
     * Returns no board (null) when the update removes the caller's own access to the board.
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun update(boardId: String, body: UpdateBoardBody, requestOptions: RequestOptions = RequestOptions.Default): Board? =
        throw NotImplementedError("BoardsApi.update is not faked: override it in your fake")

    /**
     * delete operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun delete(boardId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("BoardsApi.delete is not faked: override it in your fake")

    /**
     * listBoardAccesses operation
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listBoardAccesses(boardId: String, options: ListBoardAccessesOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): BoardAccesses =
        throw NotImplementedError("BoardsApi.listBoardAccesses is not faked: override it in your fake")

    /**
     * publishBoard operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun publishBoard(boardId: String, requestOptions: RequestOptions = RequestOptions.Default): Board =
        throw NotImplementedError("BoardsApi.publishBoard is not faked: override it in your fake")

    /**
     * unpublishBoard operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun unpublishBoard(boardId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("BoardsApi.unpublishBoard is not faked: override it in your fake")
}

/**
 * Service for Boards operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class BoardsService(client: AccountClient) : BaseService(client), BoardsApi {

    /**
     * list operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun list(options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Board> {
        val info = OperationInfo(
            service = "Boards",
            operation = "ListBoards",
            resourceType = "board",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/boards.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Board>>(body)
        }
    }

    /**
     * list operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listPage(continuation: String?, requestOptions: RequestOptions): Page<Board> {
        val info = OperationInfo(
            service = "Boards",
            operation = "ListBoards",
            resourceType = "board",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return requestPage(info, continuation, accountUrl("/boards.json"), requestOptions, {
            httpGet("/boards.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Board>>(body)
        }
    }

    /**
     * create operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun create(body: CreateBoardBody, requestOptions: RequestOptions): Board {
        val info = OperationInfo(
            service = "Boards",
            operation = "CreateBoard",
            resourceType = "board",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPost("/boards.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("name", kotlinx.serialization.json.JsonPrimitive(body.name))
                body.allAccess?.let { put("all_access", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.autoPostponePeriodInDays?.let { put("auto_postpone_period_in_days", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.publicDescription?.let { put("public_description", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Board>(body)
        }
    }

    /**
     * get operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun get(boardId: String, requestOptions: RequestOptions): Board {
        val info = OperationInfo(
            service = "Boards",
            operation = "GetBoard",
            resourceType = "board",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Board>(body)
        }
    }

    /**
     * Updates a board. Send at least one of name, all_access, auto_postpone_period_in_days or public_description: a body without any of them (including one carrying only user_ids) is a 400.
     *
     * Returns no board (null) when the update removes the caller's own access to the board.
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun update(boardId: String, body: UpdateBoardBody, requestOptions: RequestOptions): Board? {
        val info = OperationInfo(
            service = "Boards",
            operation = "UpdateBoard",
            resourceType = "board",
            isMutation = true,
            boardId = boardId,
            resourceId = null,
        )
        return requestOrNoContent(info, requestOptions, {
            httpPatch("/boards/${pathParam(boardId)}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                body.name?.let { put("name", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.allAccess?.let { put("all_access", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.autoPostponePeriodInDays?.let { put("auto_postpone_period_in_days", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.publicDescription?.let { put("public_description", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.userIds?.let { put("user_ids", kotlinx.serialization.json.JsonArray(it.map { kotlinx.serialization.json.JsonPrimitive(it) })) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Board>(body)
        }
    }

    /**
     * delete operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun delete(boardId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Boards",
            operation = "DeleteBoard",
            resourceType = "board",
            isMutation = true,
            boardId = boardId,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpDelete("/boards/${pathParam(boardId)}", operationName = info.operation)
        }) { Unit }
    }

    /**
     * listBoardAccesses operation
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listBoardAccesses(boardId: String, options: ListBoardAccessesOptions?, requestOptions: RequestOptions): BoardAccesses {
        val info = OperationInfo(
            service = "Boards",
            operation = "ListBoardAccesses",
            resourceType = "board_access",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        val qs = buildQueryString(
            "page" to options?.page,
        )
        return request(info, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/accesses.json" + qs, operationName = info.operation)
        }) { body ->
            json.decodeFromString<BoardAccesses>(body)
        }
    }

    /**
     * publishBoard operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun publishBoard(boardId: String, requestOptions: RequestOptions): Board {
        val info = OperationInfo(
            service = "Boards",
            operation = "PublishBoard",
            resourceType = "resource",
            isMutation = true,
            boardId = boardId,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPost("/boards/${pathParam(boardId)}/publication.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Board>(body)
        }
    }

    /**
     * unpublishBoard operation
     * @param boardId The board ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun unpublishBoard(boardId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Boards",
            operation = "UnpublishBoard",
            resourceType = "resource",
            isMutation = true,
            boardId = boardId,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpDelete("/boards/${pathParam(boardId)}/publication.json", operationName = info.operation)
        }) { Unit }
    }
}
