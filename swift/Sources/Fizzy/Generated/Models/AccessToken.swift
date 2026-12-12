// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct AccessToken: Codable, Sendable {
    public let createdAt: Date
    public let description: String
    public let id: String
    public let permission: AccessTokenPermission
    public var token: String?

    public init(
        createdAt: Date,
        description: String,
        id: String,
        permission: AccessTokenPermission,
        token: String? = nil
    ) {
        self.createdAt = createdAt
        self.description = description
        self.id = id
        self.permission = permission
        self.token = token
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.description = try container.decode(String.self, forKey: "description")
        self.id = try container.decode(String.self, forKey: "id")
        self.permission = try container.decode(AccessTokenPermission.self, forKey: "permission")
        self.token = try container.decodeIfPresent(String.self, forKey: "token")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.description, forKey: "description")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.permission, forKey: "permission")
        try container.encodeIfPresent(self.token, forKey: "token")
    }
}

extension AccessToken: CustomDebugStringConvertible, CustomReflectable {
    /// Every redacted member as [REDACTED] (basecamp-sdk SPEC.md §9).
    public var customMirror: Mirror {
        Mirror(self, children: [
            "createdAt": createdAt as Any,
            "description": description as Any,
            "id": id as Any,
            "permission": permission as Any,
            "token": SensitiveRendering.child(token),
        ], displayStyle: .struct)
    }

    public var debugDescription: String { SensitiveRendering.describe("AccessToken", customMirror) }
}
