// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedUser

public struct Account: Codable, Sendable {
    public let createdAt: Date
    public let id: String
    public let name: String
    public let slug: String
    public let url: String
    public var user: User?

    public init(
        createdAt: Date,
        id: String,
        name: String,
        slug: String,
        url: String,
        user: User? = nil
    ) {
        self.createdAt = createdAt
        self.id = id
        self.name = name
        self.slug = slug
        self.url = url
        self.user = user
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.id = try container.decode(String.self, forKey: "id")
        self.name = try container.decode(String.self, forKey: "name")
        self.slug = try container.decode(String.self, forKey: "slug")
        self.url = try container.decode(String.self, forKey: "url")
        self.user = try container.decodeIfPresent(User.self, forKey: "user")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.name, forKey: "name")
        try container.encode(self.slug, forKey: "slug")
        try container.encode(self.url, forKey: "url")
        try container.encodeIfPresent(self.user, forKey: "user")
    }
}
