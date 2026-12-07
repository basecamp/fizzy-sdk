// @generated from OpenAPI spec — do not edit directly
import Foundation

public struct TrayNotificationOptions: Sendable {
    public var includeRead: Bool?

    public init(includeRead: Bool? = nil) {
        self.includeRead = includeRead
    }
}

public struct ListNotificationOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


public final class NotificationsService: BaseService, @unchecked Sendable {
    public func bulkRead(accountId: String, req: BulkReadNotificationsRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Notifications", operation: "BulkReadNotifications", resourceType: "read_notification", isMutation: true),
            method: "POST",
            path: "/\(accountId)/notifications/bulk_reading.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "BulkReadNotifications"),
            requestOptions: requestOptions
        )
    }

    public func tray(accountId: String, options: TrayNotificationOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> [Notification] {
        var queryItems: [URLQueryItem] = []
        if let includeRead = options?.includeRead {
            queryItems.append(URLQueryItem(name: "include_read", value: String(includeRead)))
        }
        return try await request(
            OperationInfo(service: "Notifications", operation: "GetNotificationTray", resourceType: "notification_tray", isMutation: false),
            method: "GET",
            path: "/\(accountId)/notifications/tray.json" + queryString(queryItems),
            retryConfig: Metadata.retryConfig(for: "GetNotificationTray"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, options: ListNotificationOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Notification> {
        return try await requestPaginated(
            OperationInfo(service: "Notifications", operation: "ListNotifications", resourceType: "notification", isMutation: false),
            path: "/\(accountId)/notifications.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListNotifications"),
            requestOptions: requestOptions
        )
    }

    /// Reads one page of `list` in exactly one request (see
    /// "Single-page reads" in the README). Pass a returned `next` as
    /// `continuation` to read the page after it; nil or an empty string reads
    /// the first page. When `continuation` is set it is fetched verbatim and the
    /// filters (query parameters) passed here are ignored: the continuation
    /// carries the query of the read it continues.
    /// The path parameters are never ignored: a continuation whose path is not
    /// the one these path parameters build, or that is not an absolute URL on
    /// the configured base URL's origin, fails with `FizzyError.usage` before
    /// any request is sent.
    public func listPage(accountId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Notification> {
        return try await requestPage(
            OperationInfo(service: "Notifications", operation: "ListNotifications", resourceType: "notification", isMutation: false),
            path: "/\(accountId)/notifications.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListNotifications"),
            requestOptions: requestOptions
        )
    }

    public func read(accountId: String, notificationId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Notifications", operation: "ReadNotification", resourceType: "notification", isMutation: true),
            method: "POST",
            path: "/\(accountId)/notifications/\(notificationId)/reading.json",
            retryConfig: Metadata.retryConfig(for: "ReadNotification"),
            requestOptions: requestOptions
        )
    }

    public func unread(accountId: String, notificationId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Notifications", operation: "UnreadNotification", resourceType: "notification", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/notifications/\(notificationId)/reading.json",
            retryConfig: Metadata.retryConfig(for: "UnreadNotification"),
            requestOptions: requestOptions
        )
    }
}
