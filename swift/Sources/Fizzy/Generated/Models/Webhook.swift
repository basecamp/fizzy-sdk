// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedStringMap
import FizzySharedUser

public struct Webhook: Codable, Sendable {
    public let active: Bool
    public let createdAt: Date
    public let id: String
    public let name: String
    public let payloadUrl: String
    public let signingSecret: String
    public let subscribedActions: [String]
    public let url: String
    public var board: Board?
    public var updatedAt: Date?

    public init(
        active: Bool,
        createdAt: Date,
        id: String,
        name: String,
        payloadUrl: String,
        signingSecret: String,
        subscribedActions: [String],
        url: String,
        board: Board? = nil,
        updatedAt: Date? = nil
    ) {
        self.active = active
        self.createdAt = createdAt
        self.id = id
        self.name = name
        self.payloadUrl = payloadUrl
        self.signingSecret = signingSecret
        self.subscribedActions = subscribedActions
        self.url = url
        self.board = board
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.active = try container.decode(Bool.self, forKey: "active")
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.id = try container.decode(String.self, forKey: "id")
        self.name = try container.decode(String.self, forKey: "name")
        self.payloadUrl = try container.decode(String.self, forKey: "payloadUrl")
        self.signingSecret = try container.decode(String.self, forKey: "signingSecret")
        self.subscribedActions = try container.decode([String].self, forKey: "subscribedActions")
        self.url = try container.decode(String.self, forKey: "url")
        self.board = try container.decodeIfPresent(Board.self, forKey: "board")
        self.updatedAt = try container.decodeWireInstantIfPresent(forKey: "updatedAt")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encode(self.active, forKey: "active")
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.name, forKey: "name")
        try container.encode(self.payloadUrl, forKey: "payloadUrl")
        try container.encode(self.signingSecret, forKey: "signingSecret")
        try container.encode(self.subscribedActions, forKey: "subscribedActions")
        try container.encode(self.url, forKey: "url")
        try container.encodeIfPresent(self.board, forKey: "board")
        try container.encodeWireInstantIfPresent(self.updatedAt, forKey: "updatedAt")
    }
}
