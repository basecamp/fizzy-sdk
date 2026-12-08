// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedExportStatus
import FizzySharedUser

public struct ListUserOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


/// The `UsersService` surface as a protocol, for injecting a test double.
///
/// Depend on `any UsersServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.users` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol UsersServiceProtocol: Sendable {
    func confirmEmailAddressChange(accountId: String, userId: String, emailAddressToken: String, requestOptions: RequestOptions) async throws
    func createUserDataExport(accountId: String, userId: String, requestOptions: RequestOptions) async throws -> DataExport
    func deactivate(accountId: String, userId: String, requestOptions: RequestOptions) async throws
    func get(accountId: String, userId: String, requestOptions: RequestOptions) async throws -> User
    func userDataExport(accountId: String, userId: String, exportId: String, requestOptions: RequestOptions) async throws -> DataExport
    func list(accountId: String, options: ListUserOptions?, requestOptions: RequestOptions) async throws -> ListResult<User>
    func listPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<User>
    func requestEmailAddressChange(accountId: String, userId: String, req: RequestEmailAddressChangeRequest, requestOptions: RequestOptions) async throws
    func update(accountId: String, userId: String, req: UpdateUserRequest, requestOptions: RequestOptions) async throws -> User
}

extension UsersServiceProtocol {
    public func confirmEmailAddressChange(accountId: String, userId: String, emailAddressToken: String) async throws {
        try await confirmEmailAddressChange(accountId: accountId, userId: userId, emailAddressToken: emailAddressToken, requestOptions: .init())
    }
    public func createUserDataExport(accountId: String, userId: String) async throws -> DataExport {
        return try await createUserDataExport(accountId: accountId, userId: userId, requestOptions: .init())
    }
    public func deactivate(accountId: String, userId: String) async throws {
        try await deactivate(accountId: accountId, userId: userId, requestOptions: .init())
    }
    public func get(accountId: String, userId: String) async throws -> User {
        return try await get(accountId: accountId, userId: userId, requestOptions: .init())
    }
    public func userDataExport(accountId: String, userId: String, exportId: String) async throws -> DataExport {
        return try await userDataExport(accountId: accountId, userId: userId, exportId: exportId, requestOptions: .init())
    }
    public func list(accountId: String) async throws -> ListResult<User> {
        return try await list(accountId: accountId, options: nil, requestOptions: .init())
    }
    public func list(accountId: String, options: ListUserOptions?) async throws -> ListResult<User> {
        return try await list(accountId: accountId, options: options, requestOptions: .init())
    }
    public func list(accountId: String, requestOptions: RequestOptions) async throws -> ListResult<User> {
        return try await list(accountId: accountId, options: nil, requestOptions: requestOptions)
    }
    public func listPage(accountId: String) async throws -> Page<User> {
        return try await listPage(accountId: accountId, continuation: nil, requestOptions: .init())
    }
    public func listPage(accountId: String, continuation: String?) async throws -> Page<User> {
        return try await listPage(accountId: accountId, continuation: continuation, requestOptions: .init())
    }
    public func listPage(accountId: String, requestOptions: RequestOptions) async throws -> Page<User> {
        return try await listPage(accountId: accountId, continuation: nil, requestOptions: requestOptions)
    }
    public func requestEmailAddressChange(accountId: String, userId: String, req: RequestEmailAddressChangeRequest) async throws {
        try await requestEmailAddressChange(accountId: accountId, userId: userId, req: req, requestOptions: .init())
    }
    public func update(accountId: String, userId: String, req: UpdateUserRequest) async throws -> User {
        return try await update(accountId: accountId, userId: userId, req: req, requestOptions: .init())
    }
}

extension UsersServiceProtocol where Self: FizzyFake {
    public func confirmEmailAddressChange(accountId: String, userId: String, emailAddressToken: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "UsersService", method: "confirmEmailAddressChange", requirement: "confirmEmailAddressChange(accountId:userId:emailAddressToken:requestOptions:)")
    }
    public func createUserDataExport(accountId: String, userId: String, requestOptions: RequestOptions) async throws -> DataExport {
        throw NotFakedError(service: "UsersService", method: "createUserDataExport", requirement: "createUserDataExport(accountId:userId:requestOptions:)")
    }
    public func deactivate(accountId: String, userId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "UsersService", method: "deactivate", requirement: "deactivate(accountId:userId:requestOptions:)")
    }
    public func get(accountId: String, userId: String, requestOptions: RequestOptions) async throws -> User {
        throw NotFakedError(service: "UsersService", method: "get", requirement: "get(accountId:userId:requestOptions:)")
    }
    public func userDataExport(accountId: String, userId: String, exportId: String, requestOptions: RequestOptions) async throws -> DataExport {
        throw NotFakedError(service: "UsersService", method: "userDataExport", requirement: "userDataExport(accountId:userId:exportId:requestOptions:)")
    }
    public func list(accountId: String, options: ListUserOptions?, requestOptions: RequestOptions) async throws -> ListResult<User> {
        throw NotFakedError(service: "UsersService", method: "list", requirement: "list(accountId:options:requestOptions:)")
    }
    public func listPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<User> {
        throw NotFakedError(service: "UsersService", method: "listPage", requirement: "listPage(accountId:continuation:requestOptions:)")
    }
    public func requestEmailAddressChange(accountId: String, userId: String, req: RequestEmailAddressChangeRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "UsersService", method: "requestEmailAddressChange", requirement: "requestEmailAddressChange(accountId:userId:req:requestOptions:)")
    }
    public func update(accountId: String, userId: String, req: UpdateUserRequest, requestOptions: RequestOptions) async throws -> User {
        throw NotFakedError(service: "UsersService", method: "update", requirement: "update(accountId:userId:req:requestOptions:)")
    }
}

public final class UsersService: BaseService, @unchecked Sendable {
    public func confirmEmailAddressChange(accountId: String, userId: String, emailAddressToken: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Users", operation: "ConfirmEmailAddressChange", resourceType: "resource", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))/email_addresses/\(pathParam(emailAddressToken))/confirmation.json",
            retryConfig: Metadata.retryConfig(for: "ConfirmEmailAddressChange"),
            requestOptions: requestOptions
        )
    }

    public func createUserDataExport(accountId: String, userId: String, requestOptions: RequestOptions = .init()) async throws -> DataExport {
        return try await request(
            OperationInfo(service: "Users", operation: "CreateUserDataExport", resourceType: "user_data_export", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))/data_exports.json",
            retryConfig: Metadata.retryConfig(for: "CreateUserDataExport"),
            requestOptions: requestOptions
        )
    }

    public func deactivate(accountId: String, userId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Users", operation: "DeactivateUser", resourceType: "user", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))",
            retryConfig: Metadata.retryConfig(for: "DeactivateUser"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, userId: String, requestOptions: RequestOptions = .init()) async throws -> User {
        return try await request(
            OperationInfo(service: "Users", operation: "GetUser", resourceType: "user", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))",
            retryConfig: Metadata.retryConfig(for: "GetUser"),
            requestOptions: requestOptions
        )
    }

    public func userDataExport(accountId: String, userId: String, exportId: String, requestOptions: RequestOptions = .init()) async throws -> DataExport {
        return try await request(
            OperationInfo(service: "Users", operation: "GetUserDataExport", resourceType: "user_data_export", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))/data_exports/\(pathParam(exportId))",
            retryConfig: Metadata.retryConfig(for: "GetUserDataExport"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, options: ListUserOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<User> {
        return try await requestPaginated(
            OperationInfo(service: "Users", operation: "ListUsers", resourceType: "user", isMutation: false),
            path: "/\(pathParam(accountId))/users.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListUsers"),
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
    public func listPage(accountId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<User> {
        return try await requestPage(
            OperationInfo(service: "Users", operation: "ListUsers", resourceType: "user", isMutation: false),
            path: "/\(pathParam(accountId))/users.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListUsers"),
            requestOptions: requestOptions
        )
    }

    public func requestEmailAddressChange(accountId: String, userId: String, req: RequestEmailAddressChangeRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Users", operation: "RequestEmailAddressChange", resourceType: "resource", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))/email_addresses.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "RequestEmailAddressChange"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, userId: String, req: UpdateUserRequest, requestOptions: RequestOptions = .init()) async throws -> User {
        return try await request(
            OperationInfo(service: "Users", operation: "UpdateUser", resourceType: "user", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateUser"),
            requestOptions: requestOptions
        )
    }
}

extension UsersService: UsersServiceProtocol {}
