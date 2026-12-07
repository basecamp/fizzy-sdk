// @generated from OpenAPI spec — do not edit directly
import Foundation

public struct ListBoardAccessesBoardOptions: Sendable {
    public var page: Int32?

    public init(page: Int32? = nil) {
        self.page = page
    }
}

public struct ListBoardOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


public final class BoardsService: BaseService, @unchecked Sendable {
    public func create(accountId: String, req: CreateBoardRequest, requestOptions: RequestOptions = .init()) async throws -> Board {
        return try await request(
            OperationInfo(service: "Boards", operation: "CreateBoard", resourceType: "board", isMutation: true),
            method: "POST",
            path: "/\(accountId)/boards.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateBoard"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Boards", operation: "DeleteBoard", resourceType: "board", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/boards/\(boardId)",
            retryConfig: Metadata.retryConfig(for: "DeleteBoard"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws -> Board {
        return try await request(
            OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET",
            path: "/\(accountId)/boards/\(boardId)",
            retryConfig: Metadata.retryConfig(for: "GetBoard"),
            requestOptions: requestOptions
        )
    }

    public func listBoardAccesses(accountId: String, boardId: String, options: ListBoardAccessesBoardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> BoardAccesses {
        var queryItems: [URLQueryItem] = []
        if let page = options?.page {
            queryItems.append(URLQueryItem(name: "page", value: String(page)))
        }
        return try await request(
            OperationInfo(service: "Boards", operation: "ListBoardAccesses", resourceType: "board_access", isMutation: false),
            method: "GET",
            path: "/\(accountId)/boards/\(boardId)/accesses.json" + queryString(queryItems),
            retryConfig: Metadata.retryConfig(for: "ListBoardAccesses"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, options: ListBoardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Board> {
        return try await requestPaginated(
            OperationInfo(service: "Boards", operation: "ListBoards", resourceType: "board", isMutation: false),
            path: "/\(accountId)/boards.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListBoards"),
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
    public func listPage(accountId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Board> {
        return try await requestPage(
            OperationInfo(service: "Boards", operation: "ListBoards", resourceType: "board", isMutation: false),
            path: "/\(accountId)/boards.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListBoards"),
            requestOptions: requestOptions
        )
    }

    public func publishBoard(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Boards", operation: "PublishBoard", resourceType: "resource", isMutation: true),
            method: "POST",
            path: "/\(accountId)/boards/\(boardId)/publication.json",
            retryConfig: Metadata.retryConfig(for: "PublishBoard"),
            requestOptions: requestOptions
        )
    }

    public func unpublishBoard(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Boards", operation: "UnpublishBoard", resourceType: "resource", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/boards/\(boardId)/publication.json",
            retryConfig: Metadata.retryConfig(for: "UnpublishBoard"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, boardId: String, req: UpdateBoardRequest, requestOptions: RequestOptions = .init()) async throws -> Board {
        return try await request(
            OperationInfo(service: "Boards", operation: "UpdateBoard", resourceType: "board", isMutation: true),
            method: "PATCH",
            path: "/\(accountId)/boards/\(boardId)",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateBoard"),
            requestOptions: requestOptions
        )
    }
}
