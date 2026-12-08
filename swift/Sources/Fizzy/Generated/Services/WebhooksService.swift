// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedStringMap
import FizzySharedUser

public struct ListWebhookDeliveriesWebhookOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}

public struct ListWebhookOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


/// The `WebhooksService` surface as a protocol, for injecting a test double.
///
/// Depend on `any WebhooksServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.webhooks` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol WebhooksServiceProtocol: Sendable {
    func activate(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions) async throws
    func create(accountId: String, boardId: String, req: CreateWebhookRequest, requestOptions: RequestOptions) async throws -> Webhook
    func delete(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions) async throws
    func get(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions) async throws -> Webhook
    func listWebhookDeliveries(accountId: String, boardId: String, webhookId: String, options: ListWebhookDeliveriesWebhookOptions?, requestOptions: RequestOptions) async throws -> ListResult<WebhookDelivery>
    func listWebhookDeliveriesPage(accountId: String, boardId: String, webhookId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<WebhookDelivery>
    func list(accountId: String, boardId: String, options: ListWebhookOptions?, requestOptions: RequestOptions) async throws -> ListResult<Webhook>
    func listPage(accountId: String, boardId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Webhook>
    func update(accountId: String, boardId: String, webhookId: String, req: UpdateWebhookRequest, requestOptions: RequestOptions) async throws -> Webhook
}

extension WebhooksServiceProtocol {
    public func activate(accountId: String, boardId: String, webhookId: String) async throws {
        try await activate(accountId: accountId, boardId: boardId, webhookId: webhookId, requestOptions: .init())
    }
    public func create(accountId: String, boardId: String, req: CreateWebhookRequest) async throws -> Webhook {
        return try await create(accountId: accountId, boardId: boardId, req: req, requestOptions: .init())
    }
    public func delete(accountId: String, boardId: String, webhookId: String) async throws {
        try await delete(accountId: accountId, boardId: boardId, webhookId: webhookId, requestOptions: .init())
    }
    public func get(accountId: String, boardId: String, webhookId: String) async throws -> Webhook {
        return try await get(accountId: accountId, boardId: boardId, webhookId: webhookId, requestOptions: .init())
    }
    public func listWebhookDeliveries(accountId: String, boardId: String, webhookId: String) async throws -> ListResult<WebhookDelivery> {
        return try await listWebhookDeliveries(accountId: accountId, boardId: boardId, webhookId: webhookId, options: nil, requestOptions: .init())
    }
    public func listWebhookDeliveries(accountId: String, boardId: String, webhookId: String, options: ListWebhookDeliveriesWebhookOptions?) async throws -> ListResult<WebhookDelivery> {
        return try await listWebhookDeliveries(accountId: accountId, boardId: boardId, webhookId: webhookId, options: options, requestOptions: .init())
    }
    public func listWebhookDeliveries(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions) async throws -> ListResult<WebhookDelivery> {
        return try await listWebhookDeliveries(accountId: accountId, boardId: boardId, webhookId: webhookId, options: nil, requestOptions: requestOptions)
    }
    public func listWebhookDeliveriesPage(accountId: String, boardId: String, webhookId: String) async throws -> Page<WebhookDelivery> {
        return try await listWebhookDeliveriesPage(accountId: accountId, boardId: boardId, webhookId: webhookId, continuation: nil, requestOptions: .init())
    }
    public func listWebhookDeliveriesPage(accountId: String, boardId: String, webhookId: String, continuation: String?) async throws -> Page<WebhookDelivery> {
        return try await listWebhookDeliveriesPage(accountId: accountId, boardId: boardId, webhookId: webhookId, continuation: continuation, requestOptions: .init())
    }
    public func listWebhookDeliveriesPage(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions) async throws -> Page<WebhookDelivery> {
        return try await listWebhookDeliveriesPage(accountId: accountId, boardId: boardId, webhookId: webhookId, continuation: nil, requestOptions: requestOptions)
    }
    public func list(accountId: String, boardId: String) async throws -> ListResult<Webhook> {
        return try await list(accountId: accountId, boardId: boardId, options: nil, requestOptions: .init())
    }
    public func list(accountId: String, boardId: String, options: ListWebhookOptions?) async throws -> ListResult<Webhook> {
        return try await list(accountId: accountId, boardId: boardId, options: options, requestOptions: .init())
    }
    public func list(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> ListResult<Webhook> {
        return try await list(accountId: accountId, boardId: boardId, options: nil, requestOptions: requestOptions)
    }
    public func listPage(accountId: String, boardId: String) async throws -> Page<Webhook> {
        return try await listPage(accountId: accountId, boardId: boardId, continuation: nil, requestOptions: .init())
    }
    public func listPage(accountId: String, boardId: String, continuation: String?) async throws -> Page<Webhook> {
        return try await listPage(accountId: accountId, boardId: boardId, continuation: continuation, requestOptions: .init())
    }
    public func listPage(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> Page<Webhook> {
        return try await listPage(accountId: accountId, boardId: boardId, continuation: nil, requestOptions: requestOptions)
    }
    public func update(accountId: String, boardId: String, webhookId: String, req: UpdateWebhookRequest) async throws -> Webhook {
        return try await update(accountId: accountId, boardId: boardId, webhookId: webhookId, req: req, requestOptions: .init())
    }
}

extension WebhooksServiceProtocol where Self: FizzyFake {
    public func activate(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "WebhooksService", method: "activate", requirement: "activate(accountId:boardId:webhookId:requestOptions:)")
    }
    public func create(accountId: String, boardId: String, req: CreateWebhookRequest, requestOptions: RequestOptions) async throws -> Webhook {
        throw NotFakedError(service: "WebhooksService", method: "create", requirement: "create(accountId:boardId:req:requestOptions:)")
    }
    public func delete(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "WebhooksService", method: "delete", requirement: "delete(accountId:boardId:webhookId:requestOptions:)")
    }
    public func get(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions) async throws -> Webhook {
        throw NotFakedError(service: "WebhooksService", method: "get", requirement: "get(accountId:boardId:webhookId:requestOptions:)")
    }
    public func listWebhookDeliveries(accountId: String, boardId: String, webhookId: String, options: ListWebhookDeliveriesWebhookOptions?, requestOptions: RequestOptions) async throws -> ListResult<WebhookDelivery> {
        throw NotFakedError(service: "WebhooksService", method: "listWebhookDeliveries", requirement: "listWebhookDeliveries(accountId:boardId:webhookId:options:requestOptions:)")
    }
    public func listWebhookDeliveriesPage(accountId: String, boardId: String, webhookId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<WebhookDelivery> {
        throw NotFakedError(service: "WebhooksService", method: "listWebhookDeliveriesPage", requirement: "listWebhookDeliveriesPage(accountId:boardId:webhookId:continuation:requestOptions:)")
    }
    public func list(accountId: String, boardId: String, options: ListWebhookOptions?, requestOptions: RequestOptions) async throws -> ListResult<Webhook> {
        throw NotFakedError(service: "WebhooksService", method: "list", requirement: "list(accountId:boardId:options:requestOptions:)")
    }
    public func listPage(accountId: String, boardId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Webhook> {
        throw NotFakedError(service: "WebhooksService", method: "listPage", requirement: "listPage(accountId:boardId:continuation:requestOptions:)")
    }
    public func update(accountId: String, boardId: String, webhookId: String, req: UpdateWebhookRequest, requestOptions: RequestOptions) async throws -> Webhook {
        throw NotFakedError(service: "WebhooksService", method: "update", requirement: "update(accountId:boardId:webhookId:req:requestOptions:)")
    }
}

public final class WebhooksService: BaseService, @unchecked Sendable {
    public func activate(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Webhooks", operation: "ActivateWebhook", resourceType: "webhook", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/webhooks/\(pathParam(webhookId))/activation.json",
            retryConfig: Metadata.retryConfig(for: "ActivateWebhook"),
            requestOptions: requestOptions
        )
    }

    public func create(accountId: String, boardId: String, req: CreateWebhookRequest, requestOptions: RequestOptions = .init()) async throws -> Webhook {
        return try await request(
            OperationInfo(service: "Webhooks", operation: "CreateWebhook", resourceType: "webhook", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/webhooks.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateWebhook"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Webhooks", operation: "DeleteWebhook", resourceType: "webhook", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/webhooks/\(pathParam(webhookId))",
            retryConfig: Metadata.retryConfig(for: "DeleteWebhook"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions = .init()) async throws -> Webhook {
        return try await request(
            OperationInfo(service: "Webhooks", operation: "GetWebhook", resourceType: "webhook", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/webhooks/\(pathParam(webhookId))",
            retryConfig: Metadata.retryConfig(for: "GetWebhook"),
            requestOptions: requestOptions
        )
    }

    public func listWebhookDeliveries(accountId: String, boardId: String, webhookId: String, options: ListWebhookDeliveriesWebhookOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<WebhookDelivery> {
        return try await requestPaginated(
            OperationInfo(service: "Webhooks", operation: "ListWebhookDeliveries", resourceType: "webhook_delivery", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/webhooks/\(pathParam(webhookId))/deliveries.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListWebhookDeliveries"),
            requestOptions: requestOptions
        )
    }

    /// Reads one page of `listWebhookDeliveries` in exactly one request (see
    /// "Single-page reads" in the README). Pass a returned `next` as
    /// `continuation` to read the page after it; nil or an empty string reads
    /// the first page. When `continuation` is set it is fetched verbatim and the
    /// filters (query parameters) passed here are ignored: the continuation
    /// carries the query of the read it continues.
    /// The path parameters are never ignored: a continuation whose path is not
    /// the one these path parameters build, or that is not an absolute URL on
    /// the configured base URL's origin, fails with `FizzyError.usage` before
    /// any request is sent.
    public func listWebhookDeliveriesPage(accountId: String, boardId: String, webhookId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<WebhookDelivery> {
        return try await requestPage(
            OperationInfo(service: "Webhooks", operation: "ListWebhookDeliveries", resourceType: "webhook_delivery", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/webhooks/\(pathParam(webhookId))/deliveries.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListWebhookDeliveries"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, boardId: String, options: ListWebhookOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Webhook> {
        return try await requestPaginated(
            OperationInfo(service: "Webhooks", operation: "ListWebhooks", resourceType: "webhook", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/webhooks.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListWebhooks"),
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
    public func listPage(accountId: String, boardId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Webhook> {
        return try await requestPage(
            OperationInfo(service: "Webhooks", operation: "ListWebhooks", resourceType: "webhook", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/webhooks.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListWebhooks"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, boardId: String, webhookId: String, req: UpdateWebhookRequest, requestOptions: RequestOptions = .init()) async throws -> Webhook {
        return try await request(
            OperationInfo(service: "Webhooks", operation: "UpdateWebhook", resourceType: "webhook", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/webhooks/\(pathParam(webhookId))",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateWebhook"),
            requestOptions: requestOptions
        )
    }
}

extension WebhooksService: WebhooksServiceProtocol {}
