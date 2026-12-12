// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct CreatePushSubscriptionRequest: Codable, Sendable {
    public let authKey: String
    public let endpoint: String
    public let p256dhKey: String

    public init(authKey: String, endpoint: String, p256dhKey: String) {
        self.authKey = authKey
        self.endpoint = endpoint
        self.p256dhKey = p256dhKey
    }
}

extension CreatePushSubscriptionRequest: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Every redacted member as [REDACTED] (basecamp-sdk SPEC.md §9).
    public var customMirror: Mirror {
        Mirror(self, children: [
            "authKey": SensitiveRendering.child(authKey),
            "endpoint": endpoint as Any,
            "p256dhKey": p256dhKey as Any,
        ], displayStyle: .struct)
    }

    public var description: String { SensitiveRendering.describe("CreatePushSubscriptionRequest", customMirror) }

    public var debugDescription: String { description }
}
