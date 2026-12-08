// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedUser

public struct CreateCardReactionRequest: Codable, Sendable {
    public let content: String

    public init(content: String) {
        self.content = content
    }
}
