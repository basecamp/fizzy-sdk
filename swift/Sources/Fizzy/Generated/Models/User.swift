// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct User: Codable, Sendable {
    public let active: Bool
    public let createdAt: Date
    public let emailAddress: String
    public let id: String
    public let name: String
    public let role: UserRole
    public let url: String
    public var avatarUrl: String?

    public init(
        active: Bool,
        createdAt: Date,
        emailAddress: String,
        id: String,
        name: String,
        role: UserRole,
        url: String,
        avatarUrl: String? = nil
    ) {
        self.active = active
        self.createdAt = createdAt
        self.emailAddress = emailAddress
        self.id = id
        self.name = name
        self.role = role
        self.url = url
        self.avatarUrl = avatarUrl
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.active = try container.decode(Bool.self, forKey: "active")
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.emailAddress = try container.decode(String.self, forKey: "emailAddress")
        self.id = try container.decode(String.self, forKey: "id")
        self.name = try container.decode(String.self, forKey: "name")
        self.role = try container.decode(UserRole.self, forKey: "role")
        self.url = try container.decode(String.self, forKey: "url")
        self.avatarUrl = try container.decodeIfPresent(String.self, forKey: "avatarUrl")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encode(self.active, forKey: "active")
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.emailAddress, forKey: "emailAddress")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.name, forKey: "name")
        try container.encode(self.role, forKey: "role")
        try container.encode(self.url, forKey: "url")
        try container.encodeIfPresent(self.avatarUrl, forKey: "avatarUrl")
    }
}
