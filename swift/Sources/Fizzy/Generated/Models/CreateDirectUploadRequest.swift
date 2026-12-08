// @generated from OpenAPI spec — do not edit directly
import Foundation

public struct CreateDirectUploadRequest: Codable, Sendable {
    public let blob: DirectUploadBlob

    public init(blob: DirectUploadBlob) {
        self.blob = blob
    }
}
