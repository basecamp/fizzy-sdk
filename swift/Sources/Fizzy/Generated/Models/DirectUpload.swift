// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedStringMap

public struct DirectUpload: Codable, Sendable {
    public let attachableSgid: String
    public let byteSize: Int
    public let checksum: String
    public let contentType: String
    public let directUpload: DirectUploadMetadata
    public let filename: String
    public let id: String
    public let key: String
    public let signedId: String

    public init(
        attachableSgid: String,
        byteSize: Int,
        checksum: String,
        contentType: String,
        directUpload: DirectUploadMetadata,
        filename: String,
        id: String,
        key: String,
        signedId: String
    ) {
        self.attachableSgid = attachableSgid
        self.byteSize = byteSize
        self.checksum = checksum
        self.contentType = contentType
        self.directUpload = directUpload
        self.filename = filename
        self.id = id
        self.key = key
        self.signedId = signedId
    }
}
