// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedCard
import FizzySharedCardRef
import FizzySharedCardStatus
import FizzySharedColumn
import FizzySharedStep
import FizzySharedUser

public struct Activity: Codable, Sendable {
    public let action: String
    public let board: Board
    public let createdAt: Date
    public let creator: User
    public let description: String
    public let eventable: ActivityEventable
    public let eventableType: String
    public let id: String
    public let particulars: ActivityParticulars
    public let url: String

    public init(
        action: String,
        board: Board,
        createdAt: Date,
        creator: User,
        description: String,
        eventable: ActivityEventable,
        eventableType: String,
        id: String,
        particulars: ActivityParticulars,
        url: String
    ) {
        self.action = action
        self.board = board
        self.createdAt = createdAt
        self.creator = creator
        self.description = description
        self.eventable = eventable
        self.eventableType = eventableType
        self.id = id
        self.particulars = particulars
        self.url = url
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.action = try container.decode(String.self, forKey: "action")
        self.board = try container.decode(Board.self, forKey: "board")
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.creator = try container.decode(User.self, forKey: "creator")
        self.description = try container.decode(String.self, forKey: "description")
        self.eventable = try container.decode(ActivityEventable.self, forKey: "eventable")
        self.eventableType = try container.decode(String.self, forKey: "eventableType")
        self.id = try container.decode(String.self, forKey: "id")
        self.particulars = try container.decode(ActivityParticulars.self, forKey: "particulars")
        self.url = try container.decode(String.self, forKey: "url")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encode(self.action, forKey: "action")
        try container.encode(self.board, forKey: "board")
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.creator, forKey: "creator")
        try container.encode(self.description, forKey: "description")
        try container.encode(self.eventable, forKey: "eventable")
        try container.encode(self.eventableType, forKey: "eventableType")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.particulars, forKey: "particulars")
        try container.encode(self.url, forKey: "url")
    }
}
