// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedCardRef
import FizzySharedUser

public struct Comment: Codable, Sendable {
    public let body: RichTextBody
    public let createdAt: Date
    public let creator: User
    public let id: String
    public let updatedAt: Date
    public let url: String
    public var card: CardRef?
    public var reactionsUrl: String?

    public init(
        body: RichTextBody,
        createdAt: Date,
        creator: User,
        id: String,
        updatedAt: Date,
        url: String,
        card: CardRef? = nil,
        reactionsUrl: String? = nil
    ) {
        self.body = body
        self.createdAt = createdAt
        self.creator = creator
        self.id = id
        self.updatedAt = updatedAt
        self.url = url
        self.card = card
        self.reactionsUrl = reactionsUrl
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.body = try container.decode(RichTextBody.self, forKey: "body")
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.creator = try container.decode(User.self, forKey: "creator")
        self.id = try container.decode(String.self, forKey: "id")
        self.updatedAt = try container.decodeWireInstant(forKey: "updatedAt")
        self.url = try container.decode(String.self, forKey: "url")
        self.card = try container.decodeIfPresent(CardRef.self, forKey: "card")
        self.reactionsUrl = try container.decodeIfPresent(String.self, forKey: "reactionsUrl")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encode(self.body, forKey: "body")
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.creator, forKey: "creator")
        try container.encode(self.id, forKey: "id")
        try container.encodeWireInstant(self.updatedAt, forKey: "updatedAt")
        try container.encode(self.url, forKey: "url")
        try container.encodeIfPresent(self.card, forKey: "card")
        try container.encodeIfPresent(self.reactionsUrl, forKey: "reactionsUrl")
    }
}
