// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedCardStatus
import FizzySharedColumn
import FizzySharedUser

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


/// The `NotificationsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any NotificationsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.notifications` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol NotificationsServiceProtocol: Sendable {
    func bulkRead(accountId: String, req: BulkReadNotificationsRequest, requestOptions: RequestOptions) async throws
    func tray(accountId: String, options: TrayNotificationOptions?, requestOptions: RequestOptions) async throws -> [FizzyNotification]
    func list(accountId: String, options: ListNotificationOptions?, requestOptions: RequestOptions) async throws -> ListResult<FizzyNotification>
    func listPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<FizzyNotification>
    func read(accountId: String, notificationId: String, requestOptions: RequestOptions) async throws
    func unread(accountId: String, notificationId: String, requestOptions: RequestOptions) async throws
}

extension NotificationsServiceProtocol {
    public func bulkRead(accountId: String, req: BulkReadNotificationsRequest) async throws {
        try await bulkRead(accountId: accountId, req: req, requestOptions: .init())
    }
    public func tray(accountId: String) async throws -> [FizzyNotification] {
        return try await tray(accountId: accountId, options: nil, requestOptions: .init())
    }
    public func tray(accountId: String, options: TrayNotificationOptions?) async throws -> [FizzyNotification] {
        return try await tray(accountId: accountId, options: options, requestOptions: .init())
    }
    public func tray(accountId: String, requestOptions: RequestOptions) async throws -> [FizzyNotification] {
        return try await tray(accountId: accountId, options: nil, requestOptions: requestOptions)
    }
    public func list(accountId: String) async throws -> ListResult<FizzyNotification> {
        return try await list(accountId: accountId, options: nil, requestOptions: .init())
    }
    public func list(accountId: String, options: ListNotificationOptions?) async throws -> ListResult<FizzyNotification> {
        return try await list(accountId: accountId, options: options, requestOptions: .init())
    }
    public func list(accountId: String, requestOptions: RequestOptions) async throws -> ListResult<FizzyNotification> {
        return try await list(accountId: accountId, options: nil, requestOptions: requestOptions)
    }
    public func listPage(accountId: String) async throws -> Page<FizzyNotification> {
        return try await listPage(accountId: accountId, continuation: nil, requestOptions: .init())
    }
    public func listPage(accountId: String, continuation: String?) async throws -> Page<FizzyNotification> {
        return try await listPage(accountId: accountId, continuation: continuation, requestOptions: .init())
    }
    public func listPage(accountId: String, requestOptions: RequestOptions) async throws -> Page<FizzyNotification> {
        return try await listPage(accountId: accountId, continuation: nil, requestOptions: requestOptions)
    }
    public func read(accountId: String, notificationId: String) async throws {
        try await read(accountId: accountId, notificationId: notificationId, requestOptions: .init())
    }
    public func unread(accountId: String, notificationId: String) async throws {
        try await unread(accountId: accountId, notificationId: notificationId, requestOptions: .init())
    }
}

extension NotificationsServiceProtocol where Self: FizzyFake {
    public func bulkRead(accountId: String, req: BulkReadNotificationsRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "NotificationsService", method: "bulkRead", requirement: "bulkRead(accountId:req:requestOptions:)")
    }
    public func tray(accountId: String, options: TrayNotificationOptions?, requestOptions: RequestOptions) async throws -> [FizzyNotification] {
        throw NotFakedError(service: "NotificationsService", method: "tray", requirement: "tray(accountId:options:requestOptions:)")
    }
    public func list(accountId: String, options: ListNotificationOptions?, requestOptions: RequestOptions) async throws -> ListResult<FizzyNotification> {
        throw NotFakedError(service: "NotificationsService", method: "list", requirement: "list(accountId:options:requestOptions:)")
    }
    public func listPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<FizzyNotification> {
        throw NotFakedError(service: "NotificationsService", method: "listPage", requirement: "listPage(accountId:continuation:requestOptions:)")
    }
    public func read(accountId: String, notificationId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "NotificationsService", method: "read", requirement: "read(accountId:notificationId:requestOptions:)")
    }
    public func unread(accountId: String, notificationId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "NotificationsService", method: "unread", requirement: "unread(accountId:notificationId:requestOptions:)")
    }
}

public final class NotificationsService: BaseService, @unchecked Sendable {
    public func bulkRead(accountId: String, req: BulkReadNotificationsRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Notifications", operation: "BulkReadNotifications", resourceType: "read_notification", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/notifications/bulk_reading.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "BulkReadNotifications"),
            requestOptions: requestOptions
        )
    }

    public func tray(accountId: String, options: TrayNotificationOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> [FizzyNotification] {
        var queryItems: [URLQueryItem] = []
        if let includeRead = options?.includeRead {
            queryItems.append(URLQueryItem(name: "include_read", value: String(includeRead)))
        }
        return try await request(
            OperationInfo(service: "Notifications", operation: "GetNotificationTray", resourceType: "notification_tray", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/notifications/tray.json" + queryString(queryItems),
            retryConfig: Metadata.retryConfig(for: "GetNotificationTray"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, options: ListNotificationOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<FizzyNotification> {
        return try await requestPaginated(
            OperationInfo(service: "Notifications", operation: "ListNotifications", resourceType: "notification", isMutation: false),
            path: "/\(pathParam(accountId))/notifications.json",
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
    public func listPage(accountId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<FizzyNotification> {
        return try await requestPage(
            OperationInfo(service: "Notifications", operation: "ListNotifications", resourceType: "notification", isMutation: false),
            path: "/\(pathParam(accountId))/notifications.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListNotifications"),
            requestOptions: requestOptions
        )
    }

    public func read(accountId: String, notificationId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Notifications", operation: "ReadNotification", resourceType: "notification", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/notifications/\(pathParam(notificationId))/reading.json",
            retryConfig: Metadata.retryConfig(for: "ReadNotification"),
            requestOptions: requestOptions
        )
    }

    public func unread(accountId: String, notificationId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Notifications", operation: "UnreadNotification", resourceType: "notification", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/notifications/\(pathParam(notificationId))/reading.json",
            retryConfig: Metadata.retryConfig(for: "UnreadNotification"),
            requestOptions: requestOptions
        )
    }
}

extension NotificationsService: NotificationsServiceProtocol {}
