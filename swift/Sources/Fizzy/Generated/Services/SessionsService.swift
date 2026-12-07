// @generated from OpenAPI spec — do not edit directly
import Foundation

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
