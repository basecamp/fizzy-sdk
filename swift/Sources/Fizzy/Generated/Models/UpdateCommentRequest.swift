// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedCardRef
import FizzySharedUser

public struct UpdateCommentRequest: Codable, Sendable {
    public let body: String

    public init(body: String) {
        self.body = body
    }
}
