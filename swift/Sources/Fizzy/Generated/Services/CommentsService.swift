// @generated from OpenAPI spec — do not edit directly
import Foundation

public struct ListCommentOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


public final class CommentsService: BaseService, @unchecked Sendable {
    public func create(accountId: String, cardNumber: Int, req: CreateCommentRequest, requestOptions: RequestOptions = .init()) async throws -> Comment {
        return try await request(
            OperationInfo(service: "Comments", operation: "CreateComment", resourceType: "comment", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/comments.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateComment"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Comments", operation: "DeleteComment", resourceType: "comment", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/cards/\(cardNumber)/comments/\(commentId)",
            retryConfig: Metadata.retryConfig(for: "DeleteComment"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions = .init()) async throws -> Comment {
        return try await request(
            OperationInfo(service: "Comments", operation: "GetComment", resourceType: "comment", isMutation: false),
            method: "GET",
            path: "/\(accountId)/cards/\(cardNumber)/comments/\(commentId)",
            retryConfig: Metadata.retryConfig(for: "GetComment"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, cardNumber: Int, options: ListCommentOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Comment> {
        return try await requestPaginated(
            OperationInfo(service: "Comments", operation: "ListComments", resourceType: "comment", isMutation: false),
            path: "/\(accountId)/cards/\(cardNumber)/comments.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListComments"),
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
    public func listPage(accountId: String, cardNumber: Int, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Comment> {
        return try await requestPage(
            OperationInfo(service: "Comments", operation: "ListComments", resourceType: "comment", isMutation: false),
            path: "/\(accountId)/cards/\(cardNumber)/comments.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListComments"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, cardNumber: Int, commentId: String, req: UpdateCommentRequest, requestOptions: RequestOptions = .init()) async throws -> Comment {
        return try await request(
            OperationInfo(service: "Comments", operation: "UpdateComment", resourceType: "comment", isMutation: true),
            method: "PATCH",
            path: "/\(accountId)/cards/\(cardNumber)/comments/\(commentId)",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateComment"),
            requestOptions: requestOptions
        )
    }
}
