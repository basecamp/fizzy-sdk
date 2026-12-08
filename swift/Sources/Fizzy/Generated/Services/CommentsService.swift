// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedCardRef
import FizzySharedUser

public struct ListCommentOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


/// The `CommentsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any CommentsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.comments` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol CommentsServiceProtocol: Sendable {
    func create(accountId: String, cardNumber: Int, req: CreateCommentRequest, requestOptions: RequestOptions) async throws -> Comment
    func delete(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions) async throws
    func get(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions) async throws -> Comment
    func list(accountId: String, cardNumber: Int, options: ListCommentOptions?, requestOptions: RequestOptions) async throws -> ListResult<Comment>
    func listPage(accountId: String, cardNumber: Int, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Comment>
    func update(accountId: String, cardNumber: Int, commentId: String, req: UpdateCommentRequest, requestOptions: RequestOptions) async throws -> Comment
}

extension CommentsServiceProtocol {
    public func create(accountId: String, cardNumber: Int, req: CreateCommentRequest) async throws -> Comment {
        return try await create(accountId: accountId, cardNumber: cardNumber, req: req, requestOptions: .init())
    }
    public func delete(accountId: String, cardNumber: Int, commentId: String) async throws {
        try await delete(accountId: accountId, cardNumber: cardNumber, commentId: commentId, requestOptions: .init())
    }
    public func get(accountId: String, cardNumber: Int, commentId: String) async throws -> Comment {
        return try await get(accountId: accountId, cardNumber: cardNumber, commentId: commentId, requestOptions: .init())
    }
    public func list(accountId: String, cardNumber: Int) async throws -> ListResult<Comment> {
        return try await list(accountId: accountId, cardNumber: cardNumber, options: nil, requestOptions: .init())
    }
    public func list(accountId: String, cardNumber: Int, options: ListCommentOptions?) async throws -> ListResult<Comment> {
        return try await list(accountId: accountId, cardNumber: cardNumber, options: options, requestOptions: .init())
    }
    public func list(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws -> ListResult<Comment> {
        return try await list(accountId: accountId, cardNumber: cardNumber, options: nil, requestOptions: requestOptions)
    }
    public func listPage(accountId: String, cardNumber: Int) async throws -> Page<Comment> {
        return try await listPage(accountId: accountId, cardNumber: cardNumber, continuation: nil, requestOptions: .init())
    }
    public func listPage(accountId: String, cardNumber: Int, continuation: String?) async throws -> Page<Comment> {
        return try await listPage(accountId: accountId, cardNumber: cardNumber, continuation: continuation, requestOptions: .init())
    }
    public func listPage(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws -> Page<Comment> {
        return try await listPage(accountId: accountId, cardNumber: cardNumber, continuation: nil, requestOptions: requestOptions)
    }
    public func update(accountId: String, cardNumber: Int, commentId: String, req: UpdateCommentRequest) async throws -> Comment {
        return try await update(accountId: accountId, cardNumber: cardNumber, commentId: commentId, req: req, requestOptions: .init())
    }
}

extension CommentsServiceProtocol where Self: FizzyFake {
    public func create(accountId: String, cardNumber: Int, req: CreateCommentRequest, requestOptions: RequestOptions) async throws -> Comment {
        throw NotFakedError(service: "CommentsService", method: "create", requirement: "create(accountId:cardNumber:req:requestOptions:)")
    }
    public func delete(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CommentsService", method: "delete", requirement: "delete(accountId:cardNumber:commentId:requestOptions:)")
    }
    public func get(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions) async throws -> Comment {
        throw NotFakedError(service: "CommentsService", method: "get", requirement: "get(accountId:cardNumber:commentId:requestOptions:)")
    }
    public func list(accountId: String, cardNumber: Int, options: ListCommentOptions?, requestOptions: RequestOptions) async throws -> ListResult<Comment> {
        throw NotFakedError(service: "CommentsService", method: "list", requirement: "list(accountId:cardNumber:options:requestOptions:)")
    }
    public func listPage(accountId: String, cardNumber: Int, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Comment> {
        throw NotFakedError(service: "CommentsService", method: "listPage", requirement: "listPage(accountId:cardNumber:continuation:requestOptions:)")
    }
    public func update(accountId: String, cardNumber: Int, commentId: String, req: UpdateCommentRequest, requestOptions: RequestOptions) async throws -> Comment {
        throw NotFakedError(service: "CommentsService", method: "update", requirement: "update(accountId:cardNumber:commentId:req:requestOptions:)")
    }
}

public final class CommentsService: BaseService, @unchecked Sendable {
    public func create(accountId: String, cardNumber: Int, req: CreateCommentRequest, requestOptions: RequestOptions = .init()) async throws -> Comment {
        return try await request(
            OperationInfo(service: "Comments", operation: "CreateComment", resourceType: "comment", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/comments.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateComment"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Comments", operation: "DeleteComment", resourceType: "comment", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/comments/\(pathParam(commentId))",
            retryConfig: Metadata.retryConfig(for: "DeleteComment"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions = .init()) async throws -> Comment {
        return try await request(
            OperationInfo(service: "Comments", operation: "GetComment", resourceType: "comment", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/comments/\(pathParam(commentId))",
            retryConfig: Metadata.retryConfig(for: "GetComment"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, cardNumber: Int, options: ListCommentOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Comment> {
        return try await requestPaginated(
            OperationInfo(service: "Comments", operation: "ListComments", resourceType: "comment", isMutation: false),
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/comments.json",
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
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/comments.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListComments"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, cardNumber: Int, commentId: String, req: UpdateCommentRequest, requestOptions: RequestOptions = .init()) async throws -> Comment {
        return try await request(
            OperationInfo(service: "Comments", operation: "UpdateComment", resourceType: "comment", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/comments/\(pathParam(commentId))",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateComment"),
            requestOptions: requestOptions
        )
    }
}

extension CommentsService: CommentsServiceProtocol {}
