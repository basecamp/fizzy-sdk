// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct PendingAuthentication: Codable, Sendable {
    public let pendingAuthenticationToken: String

    public init(pendingAuthenticationToken: String) {
        self.pendingAuthenticationToken = pendingAuthenticationToken
    }
}

extension PendingAuthentication: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Every redacted member as [REDACTED] (basecamp-sdk SPEC.md §9).
    public var customMirror: Mirror {
        Mirror(self, children: [
            "pendingAuthenticationToken": SensitiveRendering.child(pendingAuthenticationToken),
        ], displayStyle: .struct)
    }

    public var description: String { SensitiveRendering.describe("PendingAuthentication", customMirror) }

    public var debugDescription: String { description }
}
