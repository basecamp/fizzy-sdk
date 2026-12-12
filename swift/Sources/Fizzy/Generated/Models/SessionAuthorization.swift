// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct SessionAuthorization: Codable, Sendable {
    public let requiresSignupCompletion: Bool
    public let sessionToken: String

    public init(requiresSignupCompletion: Bool, sessionToken: String) {
        self.requiresSignupCompletion = requiresSignupCompletion
        self.sessionToken = sessionToken
    }
}

extension SessionAuthorization: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Every redacted member as [REDACTED] (basecamp-sdk SPEC.md §9).
    public var customMirror: Mirror {
        Mirror(self, children: [
            "requiresSignupCompletion": requiresSignupCompletion as Any,
            "sessionToken": SensitiveRendering.child(sessionToken),
        ], displayStyle: .struct)
    }

    public var description: String { SensitiveRendering.describe("SessionAuthorization", customMirror) }

    public var debugDescription: String { description }
}
