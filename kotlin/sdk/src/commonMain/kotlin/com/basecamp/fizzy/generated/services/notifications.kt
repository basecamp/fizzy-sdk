package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Notifications surface as an interface, for injecting a test double.
 *
 * Depend on [NotificationsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface NotificationsApi {
    /**
     * Lists the caller's notifications. It takes no read/unread filter: the first page holds up to 100 unread notifications followed by a page of read ones, and later pages hold read ones only.
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Notification> =
        throw NotImplementedError("NotificationsApi.list is not faked: override it in your fake")

    /**
     * Lists the caller's notifications. It takes no read/unread filter: the first page holds up to 100 unread notifications followed by a page of read ones, and later pages hold read ones only. -- one page.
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
    suspend fun listPage(continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Notification> =
        throw NotImplementedError("NotificationsApi.listPage is not faked: override it in your fake")

    /**
     * Marks every unread notification of the caller read. It takes no selection.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun bulkRead(body: BulkReadNotificationsBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("NotificationsApi.bulkRead is not faked: override it in your fake")

    /**
     * tray operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun tray(options: GetNotificationTrayOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): List<Notification> =
        throw NotImplementedError("NotificationsApi.tray is not faked: override it in your fake")

    /**
     * read operation
     * @param notificationId The notification ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun read(notificationId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("NotificationsApi.read is not faked: override it in your fake")

    /**
     * unread operation
     * @param notificationId The notification ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun unread(notificationId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("NotificationsApi.unread is not faked: override it in your fake")
}

/**
 * Service for Notifications operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class NotificationsService(client: AccountClient) : BaseService(client), NotificationsApi {

    /**
     * Lists the caller's notifications. It takes no read/unread filter: the first page holds up to 100 unread notifications followed by a page of read ones, and later pages hold read ones only.
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun list(options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Notification> {
        val info = OperationInfo(
            service = "Notifications",
            operation = "ListNotifications",
            resourceType = "notification",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/notifications.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Notification>>(body)
        }
    }

    /**
     * Lists the caller's notifications. It takes no read/unread filter: the first page holds up to 100 unread notifications followed by a page of read ones, and later pages hold read ones only. -- one page.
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
    override suspend fun listPage(continuation: String?, requestOptions: RequestOptions): Page<Notification> {
        val info = OperationInfo(
            service = "Notifications",
            operation = "ListNotifications",
            resourceType = "notification",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return requestPage(info, continuation, accountUrl("/notifications.json"), requestOptions, {
            httpGet("/notifications.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Notification>>(body)
        }
    }

    /**
     * Marks every unread notification of the caller read. It takes no selection.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun bulkRead(body: BulkReadNotificationsBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Notifications",
            operation = "BulkReadNotifications",
            resourceType = "read_notification",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpPost("/notifications/bulk_reading.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                body.notificationIds?.let { put("notification_ids", kotlinx.serialization.json.JsonArray(it.map { kotlinx.serialization.json.JsonPrimitive(it) })) }
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * tray operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun tray(options: GetNotificationTrayOptions?, requestOptions: RequestOptions): List<Notification> {
        val info = OperationInfo(
            service = "Notifications",
            operation = "GetNotificationTray",
            resourceType = "notification_tray",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        val qs = buildQueryString(
            "include_read" to options?.includeRead,
        )
        return request(info, requestOptions, {
            httpGet("/notifications/tray.json" + qs, operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Notification>>(body)
        }
    }

    /**
     * read operation
     * @param notificationId The notification ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun read(notificationId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Notifications",
            operation = "ReadNotification",
            resourceType = "notification",
            isMutation = true,
            boardId = null,
            resourceId = notificationId,
        )
        request(info, requestOptions, {
            httpPost("/notifications/${pathParam(notificationId)}/reading.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * unread operation
     * @param notificationId The notification ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun unread(notificationId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Notifications",
            operation = "UnreadNotification",
            resourceType = "notification",
            isMutation = true,
            boardId = null,
            resourceId = notificationId,
        )
        request(info, requestOptions, {
            httpDelete("/notifications/${pathParam(notificationId)}/reading.json", operationName = info.operation)
        }) { Unit }
    }
}
