// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct Tag: Codable, Sendable {
    public let createdAt: Date
    public let id: String
    public let title: String
    public var url: String?

    public init(
        createdAt: Date,
        id: String,
        title: String,
        url: String? = nil
    ) {
        self.createdAt = createdAt
        self.id = id
        self.title = title
        self.url = url
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.id = try container.decode(String.self, forKey: "id")
        self.title = try container.decode(String.self, forKey: "title")
        self.url = try container.decodeIfPresent(String.self, forKey: "url")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.title, forKey: "title")
        try container.encodeIfPresent(self.url, forKey: "url")
    }
}
