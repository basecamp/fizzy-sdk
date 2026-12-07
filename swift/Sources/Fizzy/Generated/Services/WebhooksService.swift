// @generated from OpenAPI spec — do not edit directly
import Foundation

public struct ListWebhookDeliveriesWebhookOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


public final class WebhooksService: BaseService, @unchecked Sendable {
    public func activate(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Webhooks", operation: "ActivateWebhook", resourceType: "webhook", isMutation: true),
            method: "POST",
            path: "/\(accountId)/boards/\(boardId)/webhooks/\(webhookId)/activation.json",
            retryConfig: Metadata.retryConfig(for: "ActivateWebhook"),
            requestOptions: requestOptions
        )
    }

    public func create(accountId: String, boardId: String, req: CreateWebhookRequest, requestOptions: RequestOptions = .init()) async throws -> Webhook {
        return try await request(
            OperationInfo(service: "Webhooks", operation: "CreateWebhook", resourceType: "webhook", isMutation: true),
            method: "POST",
            path: "/\(accountId)/boards/\(boardId)/webhooks.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateWebhook"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Webhooks", operation: "DeleteWebhook", resourceType: "webhook", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/boards/\(boardId)/webhooks/\(webhookId)",
            retryConfig: Metadata.retryConfig(for: "DeleteWebhook"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, boardId: String, webhookId: String, requestOptions: RequestOptions = .init()) async throws -> Webhook {
        return try await request(
            OperationInfo(service: "Webhooks", operation: "GetWebhook", resourceType: "webhook", isMutation: false),
            method: "GET",
            path: "/\(accountId)/boards/\(boardId)/webhooks/\(webhookId)",
            retryConfig: Metadata.retryConfig(for: "GetWebhook"),
            requestOptions: requestOptions
        )
    }

    public func listWebhookDeliveries(accountId: String, boardId: String, webhookId: String, options: ListWebhookDeliveriesWebhookOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<WebhookDelivery> {
        return try await requestPaginated(
            OperationInfo(service: "Webhooks", operation: "ListWebhookDeliveries", resourceType: "webhook_delivery", isMutation: false),
            path: "/\(accountId)/boards/\(boardId)/webhooks/\(webhookId)/deliveries.json",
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
            path: "/\(accountId)/boards/\(boardId)/webhooks/\(webhookId)/deliveries.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListWebhookDeliveries"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws -> [Webhook] {
        return try await request(
            OperationInfo(service: "Webhooks", operation: "ListWebhooks", resourceType: "webhook", isMutation: false),
            method: "GET",
            path: "/\(accountId)/boards/\(boardId)/webhooks.json",
            retryConfig: Metadata.retryConfig(for: "ListWebhooks"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, boardId: String, webhookId: String, req: UpdateWebhookRequest, requestOptions: RequestOptions = .init()) async throws -> Webhook {
        return try await request(
            OperationInfo(service: "Webhooks", operation: "UpdateWebhook", resourceType: "webhook", isMutation: true),
            method: "PATCH",
            path: "/\(accountId)/boards/\(boardId)/webhooks/\(webhookId)",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateWebhook"),
            requestOptions: requestOptions
        )
    }
}
