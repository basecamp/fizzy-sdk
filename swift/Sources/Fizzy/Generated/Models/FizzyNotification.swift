// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedCardStatus
import FizzySharedColumn
import FizzySharedUser

public struct FizzyNotification: Codable, Sendable {
    public let createdAt: Date
    public let creator: User
    public let id: String
    public let read: Bool
    public let sourceType: String
    public let unreadCount: Int32
    public let url: String
    public var body: String?
    public var card: NotificationCard?
    public var readAt: Date?
    public var title: String?

    public init(
        createdAt: Date,
        creator: User,
        id: String,
        read: Bool,
        sourceType: String,
        unreadCount: Int32,
        url: String,
        body: String? = nil,
        card: NotificationCard? = nil,
        readAt: Date? = nil,
        title: String? = nil
    ) {
        self.createdAt = createdAt
        self.creator = creator
        self.id = id
        self.read = read
        self.sourceType = sourceType
        self.unreadCount = unreadCount
        self.url = url
        self.body = body
        self.card = card
        self.readAt = readAt
        self.title = title
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.creator = try container.decode(User.self, forKey: "creator")
        self.id = try container.decode(String.self, forKey: "id")
        self.read = try container.decode(Bool.self, forKey: "read")
        self.sourceType = try container.decode(String.self, forKey: "sourceType")
        self.unreadCount = try container.decode(Int32.self, forKey: "unreadCount")
        self.url = try container.decode(String.self, forKey: "url")
        self.body = try container.decodeIfPresent(String.self, forKey: "body")
        self.card = try container.decodeIfPresent(NotificationCard.self, forKey: "card")
        self.readAt = try container.decodeWireInstantIfPresent(forKey: "readAt")
        self.title = try container.decodeIfPresent(String.self, forKey: "title")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.creator, forKey: "creator")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.read, forKey: "read")
        try container.encode(self.sourceType, forKey: "sourceType")
        try container.encode(self.unreadCount, forKey: "unreadCount")
        try container.encode(self.url, forKey: "url")
        try container.encodeIfPresent(self.body, forKey: "body")
        try container.encodeIfPresent(self.card, forKey: "card")
        try container.encodeWireInstantIfPresent(self.readAt, forKey: "readAt")
        try container.encodeIfPresent(self.title, forKey: "title")
    }
}
