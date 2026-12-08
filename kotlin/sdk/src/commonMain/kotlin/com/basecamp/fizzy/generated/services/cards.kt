package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Cards surface as an interface, for injecting a test double.
 *
 * Depend on [CardsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface CardsApi {
    /**
     * listActivities operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listActivities(options: ListActivitiesOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Activity> =
        throw NotImplementedError("CardsApi.listActivities is not faked: override it in your fake")

    /**
     * listActivities operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listActivities] walks every page instead.
     * @param options Optional query parameters for the first page; ignored when [continuation] is given
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim and the query
     *   parameters above, required ones included, are ignored and need not be given:
     *   it already carries the query of the read it continues. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listActivitiesPage(options: ListActivitiesPageOptions? = null, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Activity> =
        throw NotImplementedError("CardsApi.listActivitiesPage is not faked: override it in your fake")

    /**
     * listClosedCards operation
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listClosedCards(boardId: String, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Card> =
        throw NotImplementedError("CardsApi.listClosedCards is not faked: override it in your fake")

    /**
     * listClosedCards operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listClosedCards] walks every page instead.
     * @param boardId The board ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listClosedCardsPage(boardId: String, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Card> =
        throw NotImplementedError("CardsApi.listClosedCardsPage is not faked: override it in your fake")

    /**
     * listPostponedCards operation
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listPostponedCards(boardId: String, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Card> =
        throw NotImplementedError("CardsApi.listPostponedCards is not faked: override it in your fake")

    /**
     * listPostponedCards operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listPostponedCards] walks every page instead.
     * @param boardId The board ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listPostponedCardsPage(boardId: String, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Card> =
        throw NotImplementedError("CardsApi.listPostponedCardsPage is not faked: override it in your fake")

    /**
     * listStreamCards operation
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listStreamCards(boardId: String, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Card> =
        throw NotImplementedError("CardsApi.listStreamCards is not faked: override it in your fake")

    /**
     * listStreamCards operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listStreamCards] walks every page instead.
     * @param boardId The board ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listStreamCardsPage(boardId: String, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Card> =
        throw NotImplementedError("CardsApi.listStreamCardsPage is not faked: override it in your fake")

    /**
     * listColumnCards operation
     * @param boardId The board ID
     * @param columnId The column ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listColumnCards(boardId: String, columnId: String, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Card> =
        throw NotImplementedError("CardsApi.listColumnCards is not faked: override it in your fake")

    /**
     * listColumnCards operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listColumnCards] walks every page instead.
     * @param boardId The board ID
     * @param columnId The column ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listColumnCardsPage(boardId: String, columnId: String, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Card> =
        throw NotImplementedError("CardsApi.listColumnCardsPage is not faked: override it in your fake")

    /**
     * list operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(options: ListCardsOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Card> =
        throw NotImplementedError("CardsApi.list is not faked: override it in your fake")

    /**
     * list operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param options Optional query parameters for the first page; ignored when [continuation] is given
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim and the query
     *   parameters above, required ones included, are ignored and need not be given:
     *   it already carries the query of the read it continues. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listPage(options: ListCardsPageOptions? = null, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Card> =
        throw NotImplementedError("CardsApi.listPage is not faked: override it in your fake")

    /**
     * create operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun create(body: CreateCardBody, requestOptions: RequestOptions = RequestOptions.Default): Card =
        throw NotImplementedError("CardsApi.create is not faked: override it in your fake")

    /**
     * get operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun get(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Card =
        throw NotImplementedError("CardsApi.get is not faked: override it in your fake")

    /**
     * Updates a card. Send at least one of title, description, image or created_at: an empty body is a 400. Moving a card between columns is TriageCard, and between boards MoveCard.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun update(cardNumber: Long, body: UpdateCardBody, requestOptions: RequestOptions = RequestOptions.Default): Card =
        throw NotImplementedError("CardsApi.update is not faked: override it in your fake")

    /**
     * delete operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun delete(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.delete is not faked: override it in your fake")

    /**
     * Assigns the user to the card, or unassigns them if they are already assigned. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun assign(cardNumber: Long, body: AssignCardBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.assign is not faked: override it in your fake")

    /**
     * move operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun move(cardNumber: Long, body: MoveCardBody, requestOptions: RequestOptions = RequestOptions.Default): Card =
        throw NotImplementedError("CardsApi.move is not faked: override it in your fake")

    /**
     * close operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun close(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.close is not faked: override it in your fake")

    /**
     * reopen operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun reopen(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.reopen is not faked: override it in your fake")

    /**
     * gold operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun gold(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.gold is not faked: override it in your fake")

    /**
     * ungold operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun ungold(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.ungold is not faked: override it in your fake")

    /**
     * deleteImage operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun deleteImage(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.deleteImage is not faked: override it in your fake")

    /**
     * Moves the card to Not Now. Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun postpone(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.postpone is not faked: override it in your fake")

    /**
     * pin operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun pin(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.pin is not faked: override it in your fake")

    /**
     * Unpins the card for the caller. Unpinning a card the caller hasn't pinned currently fails with a 500, so a retry after a success fails: not idempotent.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun unpin(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.unpin is not faked: override it in your fake")

    /**
     * publishCard operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun publishCard(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.publishCard is not faked: override it in your fake")

    /**
     * Assigns the caller to the card, or unassigns them if they are already assigned. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun selfAssign(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.selfAssign is not faked: override it in your fake")

    /**
     * Tags the card, or untags it if it already has the tag. The tag is created when the account has none with that title. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun tag(cardNumber: Long, body: TagCardBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.tag is not faked: override it in your fake")

    /**
     * Triages the card into a column of its board. Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun triage(cardNumber: Long, body: TriageCardBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.triage is not faked: override it in your fake")

    /**
     * Sends the card back to triage (Maybe?). Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun untriage(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.untriage is not faked: override it in your fake")

    /**
     * watch operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun watch(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.watch is not faked: override it in your fake")

    /**
     * unwatch operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun unwatch(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("CardsApi.unwatch is not faked: override it in your fake")

    /**
     * search operation
     * @param q q
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun search(q: String, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Card> =
        throw NotImplementedError("CardsApi.search is not faked: override it in your fake")

    /**
     * search operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [search] walks every page instead.
     * @param q q; required for the first page
     *   (a usage error before any request without it), ignored when [continuation] is given
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim and the query
     *   parameters above, required ones included, are ignored and need not be given:
     *   it already carries the query of the read it continues. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun searchPage(q: String? = null, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Card> =
        throw NotImplementedError("CardsApi.searchPage is not faked: override it in your fake")
}

/**
 * Service for Cards operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class CardsService(client: AccountClient) : BaseService(client), CardsApi {

    /**
     * listActivities operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listActivities(options: ListActivitiesOptions?, requestOptions: RequestOptions): ListResult<Activity> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListActivities",
            resourceType = "activity",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        val qs = buildQueryString(
            "creator_ids[]" to options?.creatorIds,
            "board_ids[]" to options?.boardIds,
        )
        return requestPaginated(info, options?.toPaginationOptions(), requestOptions, {
            httpGet("/activities.json" + qs, operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Activity>>(body)
        }
    }

    /**
     * listActivities operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listActivities] walks every page instead.
     * @param options Optional query parameters for the first page; ignored when [continuation] is given
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim and the query
     *   parameters above, required ones included, are ignored and need not be given:
     *   it already carries the query of the read it continues. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listActivitiesPage(options: ListActivitiesPageOptions?, continuation: String?, requestOptions: RequestOptions): Page<Activity> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListActivities",
            resourceType = "activity",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        val qs = buildQueryString(
            "creator_ids[]" to options?.creatorIds,
            "board_ids[]" to options?.boardIds,
        )
        return requestPage(info, continuation, accountUrl("/activities.json"), requestOptions, {
            httpGet("/activities.json" + qs, operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Activity>>(body)
        }
    }

    /**
     * listClosedCards operation
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listClosedCards(boardId: String, options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListClosedCards",
            resourceType = "closed_card",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns/closed.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * listClosedCards operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listClosedCards] walks every page instead.
     * @param boardId The board ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listClosedCardsPage(boardId: String, continuation: String?, requestOptions: RequestOptions): Page<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListClosedCards",
            resourceType = "closed_card",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return requestPage(info, continuation, accountUrl("/boards/${pathParam(boardId)}/columns/closed.json"), requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns/closed.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * listPostponedCards operation
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listPostponedCards(boardId: String, options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListPostponedCards",
            resourceType = "postponed_card",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns/not_now.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * listPostponedCards operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listPostponedCards] walks every page instead.
     * @param boardId The board ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listPostponedCardsPage(boardId: String, continuation: String?, requestOptions: RequestOptions): Page<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListPostponedCards",
            resourceType = "postponed_card",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return requestPage(info, continuation, accountUrl("/boards/${pathParam(boardId)}/columns/not_now.json"), requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns/not_now.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * listStreamCards operation
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listStreamCards(boardId: String, options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListStreamCards",
            resourceType = "stream_card",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns/stream.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * listStreamCards operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listStreamCards] walks every page instead.
     * @param boardId The board ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listStreamCardsPage(boardId: String, continuation: String?, requestOptions: RequestOptions): Page<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListStreamCards",
            resourceType = "stream_card",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return requestPage(info, continuation, accountUrl("/boards/${pathParam(boardId)}/columns/stream.json"), requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns/stream.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * listColumnCards operation
     * @param boardId The board ID
     * @param columnId The column ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listColumnCards(boardId: String, columnId: String, options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListColumnCards",
            resourceType = "column_card",
            isMutation = false,
            boardId = boardId,
            resourceId = columnId,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns/${pathParam(columnId)}/cards.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * listColumnCards operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listColumnCards] walks every page instead.
     * @param boardId The board ID
     * @param columnId The column ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listColumnCardsPage(boardId: String, columnId: String, continuation: String?, requestOptions: RequestOptions): Page<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListColumnCards",
            resourceType = "column_card",
            isMutation = false,
            boardId = boardId,
            resourceId = columnId,
        )
        return requestPage(info, continuation, accountUrl("/boards/${pathParam(boardId)}/columns/${pathParam(columnId)}/cards.json"), requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/columns/${pathParam(columnId)}/cards.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * list operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun list(options: ListCardsOptions?, requestOptions: RequestOptions): ListResult<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListCards",
            resourceType = "card",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        val qs = buildQueryString(
            "board_ids[]" to options?.boardIds,
            "tag_ids[]" to options?.tagIds,
            "assignee_ids[]" to options?.assigneeIds,
            "creator_ids[]" to options?.creatorIds,
            "closer_ids[]" to options?.closerIds,
            "card_ids[]" to options?.cardIds,
            "column_ids[]" to options?.columnIds,
            "indexed_by" to options?.indexedBy,
            "sorted_by" to options?.sortedBy,
            "assignment_status" to options?.assignmentStatus,
            "creation" to options?.creation,
            "closure" to options?.closure,
            "terms[]" to options?.terms,
        )
        return requestPaginated(info, options?.toPaginationOptions(), requestOptions, {
            httpGet("/cards.json" + qs, operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * list operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param options Optional query parameters for the first page; ignored when [continuation] is given
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim and the query
     *   parameters above, required ones included, are ignored and need not be given:
     *   it already carries the query of the read it continues. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listPage(options: ListCardsPageOptions?, continuation: String?, requestOptions: RequestOptions): Page<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "ListCards",
            resourceType = "card",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        val qs = buildQueryString(
            "board_ids[]" to options?.boardIds,
            "tag_ids[]" to options?.tagIds,
            "assignee_ids[]" to options?.assigneeIds,
            "creator_ids[]" to options?.creatorIds,
            "closer_ids[]" to options?.closerIds,
            "card_ids[]" to options?.cardIds,
            "column_ids[]" to options?.columnIds,
            "indexed_by" to options?.indexedBy,
            "sorted_by" to options?.sortedBy,
            "assignment_status" to options?.assignmentStatus,
            "creation" to options?.creation,
            "closure" to options?.closure,
            "terms[]" to options?.terms,
        )
        return requestPage(info, continuation, accountUrl("/cards.json"), requestOptions, {
            httpGet("/cards.json" + qs, operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * create operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun create(body: CreateCardBody, requestOptions: RequestOptions): Card {
        val info = OperationInfo(
            service = "Cards",
            operation = "CreateCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPost("/cards.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("title", kotlinx.serialization.json.JsonPrimitive(body.title))
                put("board_id", kotlinx.serialization.json.JsonPrimitive(body.boardId))
                body.description?.let { put("description", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.image?.let { put("image", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.createdAt?.let { put("created_at", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.lastActiveAt?.let { put("last_active_at", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Card>(body)
        }
    }

    /**
     * get operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun get(cardNumber: Long, requestOptions: RequestOptions): Card {
        val info = OperationInfo(
            service = "Cards",
            operation = "GetCard",
            resourceType = "card",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpGet("/cards/${pathParam(cardNumber)}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Card>(body)
        }
    }

    /**
     * Updates a card. Send at least one of title, description, image or created_at: an empty body is a 400. Moving a card between columns is TriageCard, and between boards MoveCard.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun update(cardNumber: Long, body: UpdateCardBody, requestOptions: RequestOptions): Card {
        val info = OperationInfo(
            service = "Cards",
            operation = "UpdateCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPatch("/cards/${pathParam(cardNumber)}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                body.title?.let { put("title", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.description?.let { put("description", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.image?.let { put("image", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.createdAt?.let { put("created_at", kotlinx.serialization.json.JsonPrimitive(it)) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Card>(body)
        }
    }

    /**
     * delete operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun delete(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "DeleteCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}", operationName = info.operation)
        }) { Unit }
    }

    /**
     * Assigns the user to the card, or unassigns them if they are already assigned. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun assign(cardNumber: Long, body: AssignCardBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "AssignCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/assignments.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("assignee_id", kotlinx.serialization.json.JsonPrimitive(body.assigneeId))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * move operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun move(cardNumber: Long, body: MoveCardBody, requestOptions: RequestOptions): Card {
        val info = OperationInfo(
            service = "Cards",
            operation = "MoveCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPatch("/cards/${pathParam(cardNumber)}/board.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("board_id", kotlinx.serialization.json.JsonPrimitive(body.boardId))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Card>(body)
        }
    }

    /**
     * close operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun close(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "CloseCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/closure.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * reopen operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun reopen(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "ReopenCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/closure.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * gold operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun gold(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "GoldCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/goldness.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * ungold operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun ungold(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "UngoldCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/goldness.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * deleteImage operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun deleteImage(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "DeleteCardImage",
            resourceType = "card_image",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/image.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * Moves the card to Not Now. Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun postpone(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "PostponeCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/not_now.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * pin operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun pin(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "PinCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/pin.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * Unpins the card for the caller. Unpinning a card the caller hasn't pinned currently fails with a 500, so a retry after a success fails: not idempotent.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun unpin(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "UnpinCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/pin.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * publishCard operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun publishCard(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "PublishCard",
            resourceType = "resource",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/publish.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * Assigns the caller to the card, or unassigns them if they are already assigned. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun selfAssign(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "SelfAssignCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/self_assignment.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * Tags the card, or untags it if it already has the tag. The tag is created when the account has none with that title. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun tag(cardNumber: Long, body: TagCardBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "TagCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/taggings.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("tag_title", kotlinx.serialization.json.JsonPrimitive(body.tagTitle))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * Triages the card into a column of its board. Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun triage(cardNumber: Long, body: TriageCardBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "TriageCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/triage.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("column_id", kotlinx.serialization.json.JsonPrimitive(body.columnId))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * Sends the card back to triage (Maybe?). Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun untriage(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "UnTriageCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/triage.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * watch operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun watch(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "WatchCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/watch.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * unwatch operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun unwatch(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Cards",
            operation = "UnwatchCard",
            resourceType = "card",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/watch.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * search operation
     * @param q q
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun search(q: String, options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "SearchCards",
            resourceType = "card",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        val qs = buildQueryString(
            "q" to q,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/search.json" + qs, operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }

    /**
     * search operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [search] walks every page instead.
     * @param q q; required for the first page
     *   (a usage error before any request without it), ignored when [continuation] is given
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim and the query
     *   parameters above, required ones included, are ignored and need not be given:
     *   it already carries the query of the read it continues. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun searchPage(q: String?, continuation: String?, requestOptions: RequestOptions): Page<Card> {
        val info = OperationInfo(
            service = "Cards",
            operation = "SearchCards",
            resourceType = "card",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        val qs = buildQueryString(
            "q" to q,
        )
        return requestPage(info, continuation, accountUrl("/search.json"), requestOptions, {
            if (q == null) {
                throw FizzyException.Usage("searchPage requires q unless a continuation is given")
            }
            httpGet("/search.json" + qs, operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Card>>(body)
        }
    }
}
