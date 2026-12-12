// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct RegisterDeviceRequest: Codable, Sendable {
    public var name: String?
    public let platform: String
    public let token: String

    public init(name: String? = nil, platform: String, token: String) {
        self.name = name
        self.platform = platform
        self.token = token
    }
}

extension RegisterDeviceRequest: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Every redacted member as [REDACTED] (basecamp-sdk SPEC.md §9).
    public var customMirror: Mirror {
        Mirror(self, children: [
            "name": name as Any,
            "platform": platform as Any,
            "token": SensitiveRendering.child(token),
        ], displayStyle: .struct)
    }

    public var description: String { SensitiveRendering.describe("RegisterDeviceRequest", customMirror) }

    public var debugDescription: String { description }
}
