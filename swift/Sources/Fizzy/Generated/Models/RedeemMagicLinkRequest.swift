// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct RedeemMagicLinkRequest: Codable, Sendable {
    public let code: String

    public init(code: String) {
        self.code = code
    }
}

extension RedeemMagicLinkRequest: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Every redacted member as [REDACTED] (basecamp-sdk SPEC.md §9).
    public var customMirror: Mirror {
        Mirror(self, children: [
            "code": SensitiveRendering.child(code),
        ], displayStyle: .struct)
    }

    public var description: String { SensitiveRendering.describe("RedeemMagicLinkRequest", customMirror) }

    public var debugDescription: String { description }
}
