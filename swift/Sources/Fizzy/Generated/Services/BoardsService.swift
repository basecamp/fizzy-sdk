// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedUser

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


/// The `BoardsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any BoardsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.boards` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol BoardsServiceProtocol: Sendable {
    func create(accountId: String, req: CreateBoardRequest, requestOptions: RequestOptions) async throws -> Board
    func delete(accountId: String, boardId: String, requestOptions: RequestOptions) async throws
    func get(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> Board
    func listBoardAccesses(accountId: String, boardId: String, options: ListBoardAccessesBoardOptions?, requestOptions: RequestOptions) async throws -> BoardAccesses
    func list(accountId: String, options: ListBoardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Board>
    func listPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Board>
    func publishBoard(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> Board
    func unpublishBoard(accountId: String, boardId: String, requestOptions: RequestOptions) async throws
    /// Returns no board (`nil`) when the update removes the caller's own access to the board.
    /// Fizzy answers that success with 204 No Content and no body.
    func update(accountId: String, boardId: String, req: UpdateBoardRequest, requestOptions: RequestOptions) async throws -> Board?
}

extension BoardsServiceProtocol {
    public func create(accountId: String, req: CreateBoardRequest) async throws -> Board {
        return try await create(accountId: accountId, req: req, requestOptions: .init())
    }
    public func delete(accountId: String, boardId: String) async throws {
        try await delete(accountId: accountId, boardId: boardId, requestOptions: .init())
    }
    public func get(accountId: String, boardId: String) async throws -> Board {
        return try await get(accountId: accountId, boardId: boardId, requestOptions: .init())
    }
    public func listBoardAccesses(accountId: String, boardId: String) async throws -> BoardAccesses {
        return try await listBoardAccesses(accountId: accountId, boardId: boardId, options: nil, requestOptions: .init())
    }
    public func listBoardAccesses(accountId: String, boardId: String, options: ListBoardAccessesBoardOptions?) async throws -> BoardAccesses {
        return try await listBoardAccesses(accountId: accountId, boardId: boardId, options: options, requestOptions: .init())
    }
    public func listBoardAccesses(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> BoardAccesses {
        return try await listBoardAccesses(accountId: accountId, boardId: boardId, options: nil, requestOptions: requestOptions)
    }
    public func list(accountId: String) async throws -> ListResult<Board> {
        return try await list(accountId: accountId, options: nil, requestOptions: .init())
    }
    public func list(accountId: String, options: ListBoardOptions?) async throws -> ListResult<Board> {
        return try await list(accountId: accountId, options: options, requestOptions: .init())
    }
    public func list(accountId: String, requestOptions: RequestOptions) async throws -> ListResult<Board> {
        return try await list(accountId: accountId, options: nil, requestOptions: requestOptions)
    }
    public func listPage(accountId: String) async throws -> Page<Board> {
        return try await listPage(accountId: accountId, continuation: nil, requestOptions: .init())
    }
    public func listPage(accountId: String, continuation: String?) async throws -> Page<Board> {
        return try await listPage(accountId: accountId, continuation: continuation, requestOptions: .init())
    }
    public func listPage(accountId: String, requestOptions: RequestOptions) async throws -> Page<Board> {
        return try await listPage(accountId: accountId, continuation: nil, requestOptions: requestOptions)
    }
    public func publishBoard(accountId: String, boardId: String) async throws -> Board {
        return try await publishBoard(accountId: accountId, boardId: boardId, requestOptions: .init())
    }
    public func unpublishBoard(accountId: String, boardId: String) async throws {
        try await unpublishBoard(accountId: accountId, boardId: boardId, requestOptions: .init())
    }
    public func update(accountId: String, boardId: String, req: UpdateBoardRequest) async throws -> Board? {
        return try await update(accountId: accountId, boardId: boardId, req: req, requestOptions: .init())
    }
}

extension BoardsServiceProtocol where Self: FizzyFake {
    public func create(accountId: String, req: CreateBoardRequest, requestOptions: RequestOptions) async throws -> Board {
        throw NotFakedError(service: "BoardsService", method: "create", requirement: "create(accountId:req:requestOptions:)")
    }
    public func delete(accountId: String, boardId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "BoardsService", method: "delete", requirement: "delete(accountId:boardId:requestOptions:)")
    }
    public func get(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> Board {
        throw NotFakedError(service: "BoardsService", method: "get", requirement: "get(accountId:boardId:requestOptions:)")
    }
    public func listBoardAccesses(accountId: String, boardId: String, options: ListBoardAccessesBoardOptions?, requestOptions: RequestOptions) async throws -> BoardAccesses {
        throw NotFakedError(service: "BoardsService", method: "listBoardAccesses", requirement: "listBoardAccesses(accountId:boardId:options:requestOptions:)")
    }
    public func list(accountId: String, options: ListBoardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Board> {
        throw NotFakedError(service: "BoardsService", method: "list", requirement: "list(accountId:options:requestOptions:)")
    }
    public func listPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Board> {
        throw NotFakedError(service: "BoardsService", method: "listPage", requirement: "listPage(accountId:continuation:requestOptions:)")
    }
    public func publishBoard(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> Board {
        throw NotFakedError(service: "BoardsService", method: "publishBoard", requirement: "publishBoard(accountId:boardId:requestOptions:)")
    }
    public func unpublishBoard(accountId: String, boardId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "BoardsService", method: "unpublishBoard", requirement: "unpublishBoard(accountId:boardId:requestOptions:)")
    }
    public func update(accountId: String, boardId: String, req: UpdateBoardRequest, requestOptions: RequestOptions) async throws -> Board? {
        throw NotFakedError(service: "BoardsService", method: "update", requirement: "update(accountId:boardId:req:requestOptions:)")
    }
}

public final class BoardsService: BaseService, @unchecked Sendable {
    public func create(accountId: String, req: CreateBoardRequest, requestOptions: RequestOptions = .init()) async throws -> Board {
        return try await request(
            OperationInfo(service: "Boards", operation: "CreateBoard", resourceType: "board", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/boards.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateBoard"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Boards", operation: "DeleteBoard", resourceType: "board", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))",
            retryConfig: Metadata.retryConfig(for: "DeleteBoard"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws -> Board {
        return try await request(
            OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))",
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
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/accesses.json" + queryString(queryItems),
            retryConfig: Metadata.retryConfig(for: "ListBoardAccesses"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, options: ListBoardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Board> {
        return try await requestPaginated(
            OperationInfo(service: "Boards", operation: "ListBoards", resourceType: "board", isMutation: false),
            path: "/\(pathParam(accountId))/boards.json",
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
            path: "/\(pathParam(accountId))/boards.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListBoards"),
            requestOptions: requestOptions
        )
    }

    public func publishBoard(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws -> Board {
        return try await request(
            OperationInfo(service: "Boards", operation: "PublishBoard", resourceType: "resource", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/publication.json",
            retryConfig: Metadata.retryConfig(for: "PublishBoard"),
            requestOptions: requestOptions
        )
    }

    public func unpublishBoard(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Boards", operation: "UnpublishBoard", resourceType: "resource", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/publication.json",
            retryConfig: Metadata.retryConfig(for: "UnpublishBoard"),
            requestOptions: requestOptions
        )
    }

    /// Returns no board (`nil`) when the update removes the caller's own access to the board.
    /// Fizzy answers that success with 204 No Content and no body.
    public func update(accountId: String, boardId: String, req: UpdateBoardRequest, requestOptions: RequestOptions = .init()) async throws -> Board? {
        return try await requestOptional(
            OperationInfo(service: "Boards", operation: "UpdateBoard", resourceType: "board", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateBoard"),
            requestOptions: requestOptions
        )
    }
}

extension BoardsService: BoardsServiceProtocol {}
