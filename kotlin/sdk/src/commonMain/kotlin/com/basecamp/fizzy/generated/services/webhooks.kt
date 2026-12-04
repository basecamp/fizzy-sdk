package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * Service for Webhooks operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class WebhooksService(client: AccountClient) : BaseService(client) {

    /**
     * Lists the board's webhooks. Fizzy pages this list (a Link header with rel="next"); this operation returns the first page.
     * @param boardId The board ID
     */
    suspend fun list(boardId: String): List<Webhook> {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "ListWebhooks",
            resourceType = "webhook",
            isMutation = false,
            boardId = boardId,
            resourceId = null,
        )
        return request(info, {
            httpGet("/boards/${boardId}/webhooks.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Webhook>>(body)
        }
    }

    /**
     * create operation
     * @param boardId The board ID
     * @param body Request body
     */
    suspend fun create(boardId: String, body: CreateWebhookBody): Webhook {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "CreateWebhook",
            resourceType = "webhook",
            isMutation = true,
            boardId = boardId,
            resourceId = null,
        )
        return request(info, {
            httpPost("/boards/${boardId}/webhooks.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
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
     */
    suspend fun get(boardId: String, webhookId: String): Webhook {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "GetWebhook",
            resourceType = "webhook",
            isMutation = false,
            boardId = boardId,
            resourceId = webhookId,
        )
        return request(info, {
            httpGet("/boards/${boardId}/webhooks/${webhookId}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<Webhook>(body)
        }
    }

    /**
     * Updates a webhook's name or subscribed actions. Send at least one: the controller expects a `webhook` object, so an empty body is a 400. The URL can't change after creation; delete the webhook and create a new one.
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param body Request body
     */
    suspend fun update(boardId: String, webhookId: String, body: UpdateWebhookBody): Webhook {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "UpdateWebhook",
            resourceType = "webhook",
            isMutation = true,
            boardId = boardId,
            resourceId = webhookId,
        )
        return request(info, {
            httpPatch("/boards/${boardId}/webhooks/${webhookId}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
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
     */
    suspend fun delete(boardId: String, webhookId: String): Unit {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "DeleteWebhook",
            resourceType = "webhook",
            isMutation = true,
            boardId = boardId,
            resourceId = webhookId,
        )
        request(info, {
            httpDelete("/boards/${boardId}/webhooks/${webhookId}", operationName = info.operation)
        }) { Unit }
    }

    /**
     * activate operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     */
    suspend fun activate(boardId: String, webhookId: String): Unit {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "ActivateWebhook",
            resourceType = "webhook",
            isMutation = true,
            boardId = boardId,
            resourceId = webhookId,
        )
        request(info, {
            httpPost("/boards/${boardId}/webhooks/${webhookId}/activation.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * listWebhookDeliveries operation
     * @param boardId The board ID
     * @param webhookId The webhook ID
     * @param options Optional query parameters and pagination control
     */
    suspend fun listWebhookDeliveries(boardId: String, webhookId: String, options: PaginationOptions? = null): ListResult<WebhookDelivery> {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "ListWebhookDeliveries",
            resourceType = "webhook_delivery",
            isMutation = false,
            boardId = boardId,
            resourceId = webhookId,
        )
        return requestPaginated(info, options, {
            httpGet("/boards/${boardId}/webhooks/${webhookId}/deliveries.json", operationName = info.operation)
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
     */
    suspend fun listWebhookDeliveriesPage(boardId: String, webhookId: String, continuation: String? = null): Page<WebhookDelivery> {
        val info = OperationInfo(
            service = "Webhooks",
            operation = "ListWebhookDeliveries",
            resourceType = "webhook_delivery",
            isMutation = false,
            boardId = boardId,
            resourceId = webhookId,
        )
        return requestPage(info, continuation, accountUrl("/boards/${boardId}/webhooks/${webhookId}/deliveries.json"), {
            httpGet("/boards/${boardId}/webhooks/${webhookId}/deliveries.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<WebhookDelivery>>(body)
        }
    }
}
