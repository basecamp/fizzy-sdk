// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedCard
import FizzySharedCardStatus
import FizzySharedColumn
import FizzySharedStep
import FizzySharedUser

/// The `PinsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any PinsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.pins` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol PinsServiceProtocol: Sendable {
    func list(accountId: String, requestOptions: RequestOptions) async throws -> [Card]
}

extension PinsServiceProtocol {
    public func list(accountId: String) async throws -> [Card] {
        return try await list(accountId: accountId, requestOptions: .init())
    }
}

extension PinsServiceProtocol where Self: FizzyFake {
    public func list(accountId: String, requestOptions: RequestOptions) async throws -> [Card] {
        throw NotFakedError(service: "PinsService", method: "list", requirement: "list(accountId:requestOptions:)")
    }
}

public final class PinsService: BaseService, @unchecked Sendable {
    public func list(accountId: String, requestOptions: RequestOptions = .init()) async throws -> [Card] {
        return try await request(
            OperationInfo(service: "Pins", operation: "ListPins", resourceType: "pin", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/my/pins.json",
            retryConfig: Metadata.retryConfig(for: "ListPins"),
            requestOptions: requestOptions
        )
    }
}

extension PinsService: PinsServiceProtocol {}
