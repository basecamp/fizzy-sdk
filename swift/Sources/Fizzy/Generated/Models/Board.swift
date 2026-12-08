// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedUser

public struct Board: Codable, Sendable {
    public let allAccess: Bool
    public let createdAt: Date
    public let id: String
    public let name: String
    public let url: String
    public var autoPostponePeriodInDays: Int32?
    public var creator: User?
    public var publicDescription: String?
    public var publicDescriptionHtml: String?
    public var publicUrl: String?
    public var userIds: [String]?

    public init(
        allAccess: Bool,
        createdAt: Date,
        id: String,
        name: String,
        url: String,
        autoPostponePeriodInDays: Int32? = nil,
        creator: User? = nil,
        publicDescription: String? = nil,
        publicDescriptionHtml: String? = nil,
        publicUrl: String? = nil,
        userIds: [String]? = nil
    ) {
        self.allAccess = allAccess
        self.createdAt = createdAt
        self.id = id
        self.name = name
        self.url = url
        self.autoPostponePeriodInDays = autoPostponePeriodInDays
        self.creator = creator
        self.publicDescription = publicDescription
        self.publicDescriptionHtml = publicDescriptionHtml
        self.publicUrl = publicUrl
        self.userIds = userIds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.allAccess = try container.decode(Bool.self, forKey: "allAccess")
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.id = try container.decode(String.self, forKey: "id")
        self.name = try container.decode(String.self, forKey: "name")
        self.url = try container.decode(String.self, forKey: "url")
        self.autoPostponePeriodInDays = try container.decodeIfPresent(Int32.self, forKey: "autoPostponePeriodInDays")
        self.creator = try container.decodeIfPresent(User.self, forKey: "creator")
        self.publicDescription = try container.decodeIfPresent(String.self, forKey: "publicDescription")
        self.publicDescriptionHtml = try container.decodeIfPresent(String.self, forKey: "publicDescriptionHtml")
        self.publicUrl = try container.decodeIfPresent(String.self, forKey: "publicUrl")
        self.userIds = try container.decodeIfPresent([String].self, forKey: "userIds")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encode(self.allAccess, forKey: "allAccess")
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.name, forKey: "name")
        try container.encode(self.url, forKey: "url")
        try container.encodeIfPresent(self.autoPostponePeriodInDays, forKey: "autoPostponePeriodInDays")
        try container.encodeIfPresent(self.creator, forKey: "creator")
        try container.encodeIfPresent(self.publicDescription, forKey: "publicDescription")
        try container.encodeIfPresent(self.publicDescriptionHtml, forKey: "publicDescriptionHtml")
        try container.encodeIfPresent(self.publicUrl, forKey: "publicUrl")
        try container.encodeIfPresent(self.userIds, forKey: "userIds")
    }
}
