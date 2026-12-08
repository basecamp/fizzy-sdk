// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

/// The `SessionsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any SessionsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.sessions` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol SessionsServiceProtocol: Sendable {
    func completeJoin(req: CompleteJoinRequest, requestOptions: RequestOptions) async throws
    func completeSignup(req: CompleteSignupRequest, requestOptions: RequestOptions) async throws
    func create(req: CreateSessionRequest, requestOptions: RequestOptions) async throws -> PendingAuthentication
    func destroy(requestOptions: RequestOptions) async throws
    func redeemMagicLink(req: RedeemMagicLinkRequest, requestOptions: RequestOptions) async throws -> SessionAuthorization
}

extension SessionsServiceProtocol {
    public func completeJoin(req: CompleteJoinRequest) async throws {
        try await completeJoin(req: req, requestOptions: .init())
    }
    public func completeSignup(req: CompleteSignupRequest) async throws {
        try await completeSignup(req: req, requestOptions: .init())
    }
    public func create(req: CreateSessionRequest) async throws -> PendingAuthentication {
        return try await create(req: req, requestOptions: .init())
    }
    public func destroy() async throws {
        try await destroy(requestOptions: .init())
    }
    public func redeemMagicLink(req: RedeemMagicLinkRequest) async throws -> SessionAuthorization {
        return try await redeemMagicLink(req: req, requestOptions: .init())
    }
}

extension SessionsServiceProtocol where Self: FizzyFake {
    public func completeJoin(req: CompleteJoinRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "SessionsService", method: "completeJoin", requirement: "completeJoin(req:requestOptions:)")
    }
    public func completeSignup(req: CompleteSignupRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "SessionsService", method: "completeSignup", requirement: "completeSignup(req:requestOptions:)")
    }
    public func create(req: CreateSessionRequest, requestOptions: RequestOptions) async throws -> PendingAuthentication {
        throw NotFakedError(service: "SessionsService", method: "create", requirement: "create(req:requestOptions:)")
    }
    public func destroy(requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "SessionsService", method: "destroy", requirement: "destroy(requestOptions:)")
    }
    public func redeemMagicLink(req: RedeemMagicLinkRequest, requestOptions: RequestOptions) async throws -> SessionAuthorization {
        throw NotFakedError(service: "SessionsService", method: "redeemMagicLink", requirement: "redeemMagicLink(req:requestOptions:)")
    }
}

public final class SessionsService: BaseService, @unchecked Sendable {
    public func completeJoin(req: CompleteJoinRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Sessions", operation: "CompleteJoin", resourceType: "join", isMutation: true),
            method: "POST",
            path: "/users/joins.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CompleteJoin"),
            requestOptions: requestOptions
        )
    }

    public func completeSignup(req: CompleteSignupRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Sessions", operation: "CompleteSignup", resourceType: "signup", isMutation: true),
            method: "POST",
            path: "/signup/completion.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CompleteSignup"),
            requestOptions: requestOptions
        )
    }

    public func create(req: CreateSessionRequest, requestOptions: RequestOptions = .init()) async throws -> PendingAuthentication {
        return try await request(
            OperationInfo(service: "Sessions", operation: "CreateSession", resourceType: "session", isMutation: true),
            method: "POST",
            path: "/session.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateSession"),
            requestOptions: requestOptions
        )
    }

    public func destroy(requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Sessions", operation: "DestroySession", resourceType: "session", isMutation: true),
            method: "DELETE",
            path: "/session.json",
            retryConfig: Metadata.retryConfig(for: "DestroySession"),
            requestOptions: requestOptions
        )
    }

    public func redeemMagicLink(req: RedeemMagicLinkRequest, requestOptions: RequestOptions = .init()) async throws -> SessionAuthorization {
        return try await request(
            OperationInfo(service: "Sessions", operation: "RedeemMagicLink", resourceType: "magic_link", isMutation: true),
            method: "POST",
            path: "/session/magic_link.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "RedeemMagicLink"),
            requestOptions: requestOptions
        )
    }
}

extension SessionsService: SessionsServiceProtocol {}
