// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedUser

/// The `IdentityService` surface as a protocol, for injecting a test double.
///
/// Depend on `any IdentityServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.identity` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol IdentityServiceProtocol: Sendable {
    func me(requestOptions: RequestOptions) async throws -> Identity
    func updateTimezone(accountId: String, req: UpdateMyTimezoneRequest, requestOptions: RequestOptions) async throws
}

extension IdentityServiceProtocol {
    public func me() async throws -> Identity {
        return try await me(requestOptions: .init())
    }
    public func updateTimezone(accountId: String, req: UpdateMyTimezoneRequest) async throws {
        try await updateTimezone(accountId: accountId, req: req, requestOptions: .init())
    }
}

extension IdentityServiceProtocol where Self: FizzyFake {
    public func me(requestOptions: RequestOptions) async throws -> Identity {
        throw NotFakedError(service: "IdentityService", method: "me", requirement: "me(requestOptions:)")
    }
    public func updateTimezone(accountId: String, req: UpdateMyTimezoneRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "IdentityService", method: "updateTimezone", requirement: "updateTimezone(accountId:req:requestOptions:)")
    }
}

public final class IdentityService: BaseService, @unchecked Sendable {
    public func me(requestOptions: RequestOptions = .init()) async throws -> Identity {
        return try await request(
            OperationInfo(service: "Identity", operation: "GetMyIdentity", resourceType: "my_identity", isMutation: false),
            method: "GET",
            path: "/my/identity.json",
            retryConfig: Metadata.retryConfig(for: "GetMyIdentity"),
            requestOptions: requestOptions
        )
    }

    public func updateTimezone(accountId: String, req: UpdateMyTimezoneRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Identity", operation: "UpdateMyTimezone", resourceType: "my_timezone", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/my/timezone.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateMyTimezone"),
            requestOptions: requestOptions
        )
    }
}

extension IdentityService: IdentityServiceProtocol {}
