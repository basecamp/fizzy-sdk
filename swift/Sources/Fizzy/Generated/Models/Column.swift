// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct Column: Codable, Sendable {
    public let createdAt: Date
    public let id: String
    public let name: String
    public var cardsUrl: String?
    public var color: Color?

    public init(
        createdAt: Date,
        id: String,
        name: String,
        cardsUrl: String? = nil,
        color: Color? = nil
    ) {
        self.createdAt = createdAt
        self.id = id
        self.name = name
        self.cardsUrl = cardsUrl
        self.color = color
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.id = try container.decode(String.self, forKey: "id")
        self.name = try container.decode(String.self, forKey: "name")
        self.cardsUrl = try container.decodeIfPresent(String.self, forKey: "cardsUrl")
        self.color = try container.decodeIfPresent(Color.self, forKey: "color")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.name, forKey: "name")
        try container.encodeIfPresent(self.cardsUrl, forKey: "cardsUrl")
        try container.encodeIfPresent(self.color, forKey: "color")
    }
}
