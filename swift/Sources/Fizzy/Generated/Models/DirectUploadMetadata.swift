// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedStringMap

public struct DirectUploadMetadata: Codable, Sendable {
    public let headers: StringMap
    public let url: String

    public init(headers: StringMap, url: String) {
        self.headers = headers
        self.url = url
    }
}
