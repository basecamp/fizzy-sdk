// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedStringMap

/// The `UploadsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any UploadsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.uploads` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol UploadsServiceProtocol: Sendable {
    func createDirect(accountId: String, req: CreateDirectUploadRequest, requestOptions: RequestOptions) async throws -> DirectUpload
}

extension UploadsServiceProtocol {
    public func createDirect(accountId: String, req: CreateDirectUploadRequest) async throws -> DirectUpload {
        return try await createDirect(accountId: accountId, req: req, requestOptions: .init())
    }
}

extension UploadsServiceProtocol where Self: FizzyFake {
    public func createDirect(accountId: String, req: CreateDirectUploadRequest, requestOptions: RequestOptions) async throws -> DirectUpload {
        throw NotFakedError(service: "UploadsService", method: "createDirect", requirement: "createDirect(accountId:req:requestOptions:)")
    }
}

public final class UploadsService: BaseService, @unchecked Sendable {
    public func createDirect(accountId: String, req: CreateDirectUploadRequest, requestOptions: RequestOptions = .init()) async throws -> DirectUpload {
        return try await request(
            OperationInfo(service: "Uploads", operation: "CreateDirectUpload", resourceType: "direct_upload", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/rails/active_storage/direct_uploads",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateDirectUpload"),
            requestOptions: requestOptions
        )
    }
}

extension UploadsService: UploadsServiceProtocol {}
