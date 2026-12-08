// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct RedeemMagicLinkRequest: Codable, Sendable {
    public let code: String

    public init(code: String) {
        self.code = code
    }
}
