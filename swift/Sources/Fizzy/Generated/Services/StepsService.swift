// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedStep

/// The `StepsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any StepsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.steps` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol StepsServiceProtocol: Sendable {
    func create(accountId: String, cardNumber: Int, req: CreateStepRequest, requestOptions: RequestOptions) async throws -> Step
    func delete(accountId: String, cardNumber: Int, stepId: String, requestOptions: RequestOptions) async throws
    func get(accountId: String, cardNumber: Int, stepId: String, requestOptions: RequestOptions) async throws -> Step
    func list(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws -> [Step]
    func update(accountId: String, cardNumber: Int, stepId: String, req: UpdateStepRequest, requestOptions: RequestOptions) async throws -> Step
}

extension StepsServiceProtocol {
    public func create(accountId: String, cardNumber: Int, req: CreateStepRequest) async throws -> Step {
        return try await create(accountId: accountId, cardNumber: cardNumber, req: req, requestOptions: .init())
    }
    public func delete(accountId: String, cardNumber: Int, stepId: String) async throws {
        try await delete(accountId: accountId, cardNumber: cardNumber, stepId: stepId, requestOptions: .init())
    }
    public func get(accountId: String, cardNumber: Int, stepId: String) async throws -> Step {
        return try await get(accountId: accountId, cardNumber: cardNumber, stepId: stepId, requestOptions: .init())
    }
    public func list(accountId: String, cardNumber: Int) async throws -> [Step] {
        return try await list(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func update(accountId: String, cardNumber: Int, stepId: String, req: UpdateStepRequest) async throws -> Step {
        return try await update(accountId: accountId, cardNumber: cardNumber, stepId: stepId, req: req, requestOptions: .init())
    }
}

extension StepsServiceProtocol where Self: FizzyFake {
    public func create(accountId: String, cardNumber: Int, req: CreateStepRequest, requestOptions: RequestOptions) async throws -> Step {
        throw NotFakedError(service: "StepsService", method: "create", requirement: "create(accountId:cardNumber:req:requestOptions:)")
    }
    public func delete(accountId: String, cardNumber: Int, stepId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "StepsService", method: "delete", requirement: "delete(accountId:cardNumber:stepId:requestOptions:)")
    }
    public func get(accountId: String, cardNumber: Int, stepId: String, requestOptions: RequestOptions) async throws -> Step {
        throw NotFakedError(service: "StepsService", method: "get", requirement: "get(accountId:cardNumber:stepId:requestOptions:)")
    }
    public func list(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws -> [Step] {
        throw NotFakedError(service: "StepsService", method: "list", requirement: "list(accountId:cardNumber:requestOptions:)")
    }
    public func update(accountId: String, cardNumber: Int, stepId: String, req: UpdateStepRequest, requestOptions: RequestOptions) async throws -> Step {
        throw NotFakedError(service: "StepsService", method: "update", requirement: "update(accountId:cardNumber:stepId:req:requestOptions:)")
    }
}

public final class StepsService: BaseService, @unchecked Sendable {
    public func create(accountId: String, cardNumber: Int, req: CreateStepRequest, requestOptions: RequestOptions = .init()) async throws -> Step {
        return try await request(
            OperationInfo(service: "Steps", operation: "CreateStep", resourceType: "step", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/steps.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateStep"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, cardNumber: Int, stepId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Steps", operation: "DeleteStep", resourceType: "step", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/steps/\(pathParam(stepId))",
            retryConfig: Metadata.retryConfig(for: "DeleteStep"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, cardNumber: Int, stepId: String, requestOptions: RequestOptions = .init()) async throws -> Step {
        return try await request(
            OperationInfo(service: "Steps", operation: "GetStep", resourceType: "step", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/steps/\(pathParam(stepId))",
            retryConfig: Metadata.retryConfig(for: "GetStep"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws -> [Step] {
        return try await request(
            OperationInfo(service: "Steps", operation: "ListSteps", resourceType: "step", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/steps.json",
            retryConfig: Metadata.retryConfig(for: "ListSteps"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, cardNumber: Int, stepId: String, req: UpdateStepRequest, requestOptions: RequestOptions = .init()) async throws -> Step {
        return try await request(
            OperationInfo(service: "Steps", operation: "UpdateStep", resourceType: "step", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/steps/\(pathParam(stepId))",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateStep"),
            requestOptions: requestOptions
        )
    }
}

extension StepsService: StepsServiceProtocol {}
