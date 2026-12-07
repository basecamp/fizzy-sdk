// @generated from OpenAPI spec — do not edit directly
import Foundation

public final class StepsService: BaseService, @unchecked Sendable {
    public func create(accountId: String, cardNumber: Int, req: CreateStepRequest, requestOptions: RequestOptions = .init()) async throws -> Step {
        return try await request(
            OperationInfo(service: "Steps", operation: "CreateStep", resourceType: "step", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/steps.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateStep"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, cardNumber: Int, stepId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Steps", operation: "DeleteStep", resourceType: "step", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/cards/\(cardNumber)/steps/\(stepId)",
            retryConfig: Metadata.retryConfig(for: "DeleteStep"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, cardNumber: Int, stepId: String, requestOptions: RequestOptions = .init()) async throws -> Step {
        return try await request(
            OperationInfo(service: "Steps", operation: "GetStep", resourceType: "step", isMutation: false),
            method: "GET",
            path: "/\(accountId)/cards/\(cardNumber)/steps/\(stepId)",
            retryConfig: Metadata.retryConfig(for: "GetStep"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws -> [Step] {
        return try await request(
            OperationInfo(service: "Steps", operation: "ListSteps", resourceType: "step", isMutation: false),
            method: "GET",
            path: "/\(accountId)/cards/\(cardNumber)/steps.json",
            retryConfig: Metadata.retryConfig(for: "ListSteps"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, cardNumber: Int, stepId: String, req: UpdateStepRequest, requestOptions: RequestOptions = .init()) async throws -> Step {
        return try await request(
            OperationInfo(service: "Steps", operation: "UpdateStep", resourceType: "step", isMutation: true),
            method: "PATCH",
            path: "/\(accountId)/cards/\(cardNumber)/steps/\(stepId)",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateStep"),
            requestOptions: requestOptions
        )
    }
}
