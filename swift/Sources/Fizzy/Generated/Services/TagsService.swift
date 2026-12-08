// @generated from OpenAPI spec — do not edit directly
import Foundation

public struct ListTagOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


public final class TagsService: BaseService, @unchecked Sendable {
    public func list(accountId: String, options: ListTagOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Tag> {
        return try await requestPaginated(
            OperationInfo(service: "Tags", operation: "ListTags", resourceType: "tag", isMutation: false),
            path: "/\(accountId)/tags.json",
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
            path: "/\(accountId)/tags.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListTags"),
            requestOptions: requestOptions
        )
    }
}
