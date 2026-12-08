// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct ListTagOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


/// The `TagsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any TagsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.tags` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol TagsServiceProtocol: Sendable {
    func list(accountId: String, options: ListTagOptions?, requestOptions: RequestOptions) async throws -> ListResult<Tag>
    func listPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Tag>
}

extension TagsServiceProtocol {
    public func list(accountId: String) async throws -> ListResult<Tag> {
        return try await list(accountId: accountId, options: nil, requestOptions: .init())
    }
    public func list(accountId: String, options: ListTagOptions?) async throws -> ListResult<Tag> {
        return try await list(accountId: accountId, options: options, requestOptions: .init())
    }
    public func list(accountId: String, requestOptions: RequestOptions) async throws -> ListResult<Tag> {
        return try await list(accountId: accountId, options: nil, requestOptions: requestOptions)
    }
    public func listPage(accountId: String) async throws -> Page<Tag> {
        return try await listPage(accountId: accountId, continuation: nil, requestOptions: .init())
    }
    public func listPage(accountId: String, continuation: String?) async throws -> Page<Tag> {
        return try await listPage(accountId: accountId, continuation: continuation, requestOptions: .init())
    }
    public func listPage(accountId: String, requestOptions: RequestOptions) async throws -> Page<Tag> {
        return try await listPage(accountId: accountId, continuation: nil, requestOptions: requestOptions)
    }
}

extension TagsServiceProtocol where Self: FizzyFake {
    public func list(accountId: String, options: ListTagOptions?, requestOptions: RequestOptions) async throws -> ListResult<Tag> {
        throw NotFakedError(service: "TagsService", method: "list", requirement: "list(accountId:options:requestOptions:)")
    }
    public func listPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Tag> {
        throw NotFakedError(service: "TagsService", method: "listPage", requirement: "listPage(accountId:continuation:requestOptions:)")
    }
}

public final class TagsService: BaseService, @unchecked Sendable {
    public func list(accountId: String, options: ListTagOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Tag> {
        return try await requestPaginated(
            OperationInfo(service: "Tags", operation: "ListTags", resourceType: "tag", isMutation: false),
            path: "/\(pathParam(accountId))/tags.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListTags"),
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
    public func listPage(accountId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Tag> {
        return try await requestPage(
            OperationInfo(service: "Tags", operation: "ListTags", resourceType: "tag", isMutation: false),
            path: "/\(pathParam(accountId))/tags.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListTags"),
            requestOptions: requestOptions
        )
    }
}

extension TagsService: TagsServiceProtocol {}
