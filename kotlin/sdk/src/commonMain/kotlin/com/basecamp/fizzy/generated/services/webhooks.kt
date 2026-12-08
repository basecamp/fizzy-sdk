package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Webhooks surface as an interface, for injecting a test double.
 *
 * Depend on [WebhooksApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface WebhooksApi {
    /**
     * Lists the board's webhooks. Fizzy pages this list (a Link header with rel="next"); this operation returns the first page.
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(boardId: String, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Webhook> =
        throw NotImplementedError("WebhooksApi.list is not faked: override it in your fake")

    /**
     * Lists the board's webhooks. Fizzy pages this list (a Link header with rel="next"); this operation returns the first page. -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param boardId The board ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listPage(boardId: String, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Webhook> =
        throw NotImplementedError("WebhooksApi.listPage is not faked: override it in your fake")

    /**
     * create operation
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun create(boardId: String, body: CreateWebhookBody, requestOptions: RequestOptions = RequestOptions.Default): Webhook =
        throw NotImplementedError("WebhooksApi.create is not faked: override it in your fake")

    /**
     * get operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun get(boardId: String, webhookId: String, requestOptions: RequestOptions = RequestOptions.Default): Webhook =
        throw NotImplementedError("WebhooksApi.get is not faked: override it in your fake")

    /**
     * Updates a webhook's name or subscribed actions. Send at least one: an empty body is a 400. The URL can't change after creation; delete the webhook and create a new one.
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun update(boardId: String, webhookId: String, body: UpdateWebhookBody, requestOptions: RequestOptions = RequestOptions.Default): Webhook =
        throw NotImplementedError("WebhooksApi.update is not faked: override it in your fake")

    /**
     * delete operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun delete(boardId: String, webhookId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("WebhooksApi.delete is not faked: override it in your fake")

    /**
     * activate operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun activate(boardId: String, webhookId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("WebhooksApi.activate is not faked: override it in your fake")

    /**
     * listWebhookDeliveries operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listWebhookDeliveries(boardId: String, webhookId: String, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<WebhookDelivery> =
        throw NotImplementedError("WebhooksApi.listWebhookDeliveries is not faked: override it in your fake")

    /**
     * listWebhookDeliveries operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listWebhookDeliveries] walks every page instead.
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listWebhookDeliveriesPage(boardId: String, webhookId: String, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<WebhookDelivery> =
        throw NotImplementedError("WebhooksApi.listWebhookDeliveriesPage is not faked: override it in your fake")
}

/**
 * Service for Webhooks operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class WebhooksService(client: AccountClient) : BaseService(client), WebhooksApi {

    /**
     * Lists the board's webhooks. Fizzy pages this list (a Link header with rel="next"); this operation returns the first page.
     * @param boardId The board ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun list(boardId: String, options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Webhook> {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "ListWebhooks",
            resourceType = "webhook",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/webhooks.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Webhook>>(body)
        }
    }

    /**
     * Lists the board's webhooks. Fizzy pages this list (a Link header with rel="next"); this operation returns the first page. -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param boardId The board ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listPage(boardId: String, continuation: String?, requestOptions: RequestOptions): Page<Webhook> {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "ListWebhooks",
            resourceType = "webhook",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return requestPage(info, continuation, accountUrl("/boards/${pathParam(boardId)}/webhooks.json"), requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/webhooks.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Webhook>>(body)
        }
    }

    /**
     * create operation
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun create(boardId: String, body: CreateWebhookBody, requestOptions: RequestOptions): Webhook {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "CreateWebhook",
            resourceType = "webhook",
            isMutation = true,
            boardId = boardId,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPost("/boards/${pathParam(boardId)}/webhooks.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("name", kotlinx.serialization.json.JsonPrimitive(body.name))
                put("url", kotlinx.serialization.json.JsonPrimitive(body.url))
                body.subscribedActions?.let { put("subscribed_actions", kotlinx.serialization.json.JsonArray(it.map { kotlinx.serialization.json.JsonPrimitive(it) })) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Webhook>(body)
        }
    }

    /**
     * get operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun get(boardId: String, webhookId: String, requestOptions: RequestOptions): Webhook {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "GetWebhook",
            resourceType = "webhook",
            isMutation = false,
            boardId = boardId,
            resourceId = webhookId,
        )
        return request(info, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/webhooks/${pathParam(webhookId)}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Webhook>(body)
        }
    }

    /**
     * Updates a webhook's name or subscribed actions. Send at least one: an empty body is a 400. The URL can't change after creation; delete the webhook and create a new one.
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun update(boardId: String, webhookId: String, body: UpdateWebhookBody, requestOptions: RequestOptions): Webhook {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "UpdateWebhook",
            resourceType = "webhook",
            isMutation = true,
            boardId = boardId,
            resourceId = webhookId,
        )
        return request(info, requestOptions, {
            httpPatch("/boards/${pathParam(boardId)}/webhooks/${pathParam(webhookId)}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                body.name?.let { put("name", kotlinx.serialization.json.JsonPrimitive(it)) }
                body.subscribedActions?.let { put("subscribed_actions", kotlinx.serialization.json.JsonArray(it.map { kotlinx.serialization.json.JsonPrimitive(it) })) }
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Webhook>(body)
        }
    }

    /**
     * delete operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun delete(boardId: String, webhookId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "DeleteWebhook",
            resourceType = "webhook",
            isMutation = true,
            boardId = boardId,
            resourceId = webhookId,
        )
        request(info, requestOptions, {
            httpDelete("/boards/${pathParam(boardId)}/webhooks/${pathParam(webhookId)}", operationName = info.operation)
        }) { Unit }
    }

    /**
     * activate operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun activate(boardId: String, webhookId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "ActivateWebhook",
            resourceType = "webhook",
            isMutation = true,
            boardId = boardId,
            resourceId = webhookId,
        )
        request(info, requestOptions, {
            httpPost("/boards/${pathParam(boardId)}/webhooks/${pathParam(webhookId)}/activation.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * listWebhookDeliveries operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listWebhookDeliveries(boardId: String, webhookId: String, options: PaginationOptions?, requestOptions: RequestOptions): ListResult<WebhookDelivery> {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "ListWebhookDeliveries",
            resourceType = "webhook_delivery",
            isMutation = false,
            boardId = boardId,
            resourceId = webhookId,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/webhooks/${pathParam(webhookId)}/deliveries.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<WebhookDelivery>>(body)
        }
    }

    /**
     * listWebhookDeliveries operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [listWebhookDeliveries] walks every page instead.
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    override suspend fun listWebhookDeliveriesPage(boardId: String, webhookId: String, continuation: String?, requestOptions: RequestOptions): Page<WebhookDelivery> {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "ListWebhookDeliveries",
            resourceType = "webhook_delivery",
            isMutation = false,
            boardId = boardId,
            resourceId = webhookId,
        )
        return requestPage(info, continuation, accountUrl("/boards/${pathParam(boardId)}/webhooks/${pathParam(webhookId)}/deliveries.json"), requestOptions, {
            httpGet("/boards/${pathParam(boardId)}/webhooks/${pathParam(webhookId)}/deliveries.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<WebhookDelivery>>(body)
        }
    }
}
