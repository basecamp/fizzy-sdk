// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedColumn

/// The `ColumnsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any ColumnsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.columns` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol ColumnsServiceProtocol: Sendable {
    func create(accountId: String, boardId: String, req: CreateColumnRequest, requestOptions: RequestOptions) async throws -> Column
    func delete(accountId: String, boardId: String, columnId: String, requestOptions: RequestOptions) async throws
    func get(accountId: String, boardId: String, columnId: String, requestOptions: RequestOptions) async throws -> Column
    func list(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> [Column]
    func update(accountId: String, boardId: String, columnId: String, req: UpdateColumnRequest, requestOptions: RequestOptions) async throws -> Column
}

extension ColumnsServiceProtocol {
    public func create(accountId: String, boardId: String, req: CreateColumnRequest) async throws -> Column {
        return try await create(accountId: accountId, boardId: boardId, req: req, requestOptions: .init())
    }
    public func delete(accountId: String, boardId: String, columnId: String) async throws {
        try await delete(accountId: accountId, boardId: boardId, columnId: columnId, requestOptions: .init())
    }
    public func get(accountId: String, boardId: String, columnId: String) async throws -> Column {
        return try await get(accountId: accountId, boardId: boardId, columnId: columnId, requestOptions: .init())
    }
    public func list(accountId: String, boardId: String) async throws -> [Column] {
        return try await list(accountId: accountId, boardId: boardId, requestOptions: .init())
    }
    public func update(accountId: String, boardId: String, columnId: String, req: UpdateColumnRequest) async throws -> Column {
        return try await update(accountId: accountId, boardId: boardId, columnId: columnId, req: req, requestOptions: .init())
    }
}

extension ColumnsServiceProtocol where Self: FizzyFake {
    public func create(accountId: String, boardId: String, req: CreateColumnRequest, requestOptions: RequestOptions) async throws -> Column {
        throw NotFakedError(service: "ColumnsService", method: "create", requirement: "create(accountId:boardId:req:requestOptions:)")
    }
    public func delete(accountId: String, boardId: String, columnId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "ColumnsService", method: "delete", requirement: "delete(accountId:boardId:columnId:requestOptions:)")
    }
    public func get(accountId: String, boardId: String, columnId: String, requestOptions: RequestOptions) async throws -> Column {
        throw NotFakedError(service: "ColumnsService", method: "get", requirement: "get(accountId:boardId:columnId:requestOptions:)")
    }
    public func list(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> [Column] {
        throw NotFakedError(service: "ColumnsService", method: "list", requirement: "list(accountId:boardId:requestOptions:)")
    }
    public func update(accountId: String, boardId: String, columnId: String, req: UpdateColumnRequest, requestOptions: RequestOptions) async throws -> Column {
        throw NotFakedError(service: "ColumnsService", method: "update", requirement: "update(accountId:boardId:columnId:req:requestOptions:)")
    }
}

public final class ColumnsService: BaseService, @unchecked Sendable {
    public func create(accountId: String, boardId: String, req: CreateColumnRequest, requestOptions: RequestOptions = .init()) async throws -> Column {
        return try await request(
            OperationInfo(service: "Columns", operation: "CreateColumn", resourceType: "column", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateColumn"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, boardId: String, columnId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Columns", operation: "DeleteColumn", resourceType: "column", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/\(pathParam(columnId))",
            retryConfig: Metadata.retryConfig(for: "DeleteColumn"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, boardId: String, columnId: String, requestOptions: RequestOptions = .init()) async throws -> Column {
        return try await request(
            OperationInfo(service: "Columns", operation: "GetColumn", resourceType: "column", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/\(pathParam(columnId))",
            retryConfig: Metadata.retryConfig(for: "GetColumn"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, boardId: String, requestOptions: RequestOptions = .init()) async throws -> [Column] {
        return try await request(
            OperationInfo(service: "Columns", operation: "ListColumns", resourceType: "column", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns.json",
            retryConfig: Metadata.retryConfig(for: "ListColumns"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, boardId: String, columnId: String, req: UpdateColumnRequest, requestOptions: RequestOptions = .init()) async throws -> Column {
        return try await request(
            OperationInfo(service: "Columns", operation: "UpdateColumn", resourceType: "column", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/\(pathParam(columnId))",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateColumn"),
            requestOptions: requestOptions
        )
    }
}

extension ColumnsService: ColumnsServiceProtocol {}
