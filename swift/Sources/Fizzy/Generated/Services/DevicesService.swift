// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

/// The `DevicesService` surface as a protocol, for injecting a test double.
///
/// Depend on `any DevicesServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.devices` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol DevicesServiceProtocol: Sendable {
    func register(accountId: String, req: RegisterDeviceRequest, requestOptions: RequestOptions) async throws
    func unregister(accountId: String, deviceToken: String, requestOptions: RequestOptions) async throws
}

extension DevicesServiceProtocol {
    public func register(accountId: String, req: RegisterDeviceRequest) async throws {
        try await register(accountId: accountId, req: req, requestOptions: .init())
    }
    public func unregister(accountId: String, deviceToken: String) async throws {
        try await unregister(accountId: accountId, deviceToken: deviceToken, requestOptions: .init())
    }
}

extension DevicesServiceProtocol where Self: FizzyFake {
    public func register(accountId: String, req: RegisterDeviceRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "DevicesService", method: "register", requirement: "register(accountId:req:requestOptions:)")
    }
    public func unregister(accountId: String, deviceToken: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "DevicesService", method: "unregister", requirement: "unregister(accountId:deviceToken:requestOptions:)")
    }
}

public final class DevicesService: BaseService, @unchecked Sendable {
    public func register(accountId: String, req: RegisterDeviceRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Devices", operation: "RegisterDevice", resourceType: "device", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/devices",
            body: req,
            retryConfig: Metadata.retryConfig(for: "RegisterDevice"),
            requestOptions: requestOptions
        )
    }

    public func unregister(accountId: String, deviceToken: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Devices", operation: "UnregisterDevice", resourceType: "device", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/devices/\(pathParam(deviceToken))",
            retryConfig: Metadata.retryConfig(for: "UnregisterDevice"),
            requestOptions: requestOptions
        )
    }
}

extension DevicesService: DevicesServiceProtocol {}
