// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedCardStatus
import FizzySharedColumn
import FizzySharedStep
import FizzySharedUser

public struct Card: Codable, Sendable {
    public let closed: Bool
    public let createdAt: Date
    public let golden: Bool
    public let hasAttachments: Bool
    public let id: String
    public let number: Int32
    public let postponed: Bool
    public let status: CardStatus
    public let title: String
    public let url: String
    public var assignees: [User]?
    public var board: Board?
    public var column: Column?
    public var commentsUrl: String?
    public var creator: User?
    public var description: String?
    public var descriptionHtml: String?
    public var hasMoreAssignees: Bool?
    public var imageUrl: String?
    public var lastActiveAt: Date?
    public var reactionsUrl: String?
    public var steps: [Step]?
    public var tags: [String]?

    public init(
        closed: Bool,
        createdAt: Date,
        golden: Bool,
        hasAttachments: Bool,
        id: String,
        number: Int32,
        postponed: Bool,
        status: CardStatus,
        title: String,
        url: String,
        assignees: [User]? = nil,
        board: Board? = nil,
        column: Column? = nil,
        commentsUrl: String? = nil,
        creator: User? = nil,
        description: String? = nil,
        descriptionHtml: String? = nil,
        hasMoreAssignees: Bool? = nil,
        imageUrl: String? = nil,
        lastActiveAt: Date? = nil,
        reactionsUrl: String? = nil,
        steps: [Step]? = nil,
        tags: [String]? = nil
    ) {
        self.closed = closed
        self.createdAt = createdAt
        self.golden = golden
        self.hasAttachments = hasAttachments
        self.id = id
        self.number = number
        self.postponed = postponed
        self.status = status
        self.title = title
        self.url = url
        self.assignees = assignees
        self.board = board
        self.column = column
        self.commentsUrl = commentsUrl
        self.creator = creator
        self.description = description
        self.descriptionHtml = descriptionHtml
        self.hasMoreAssignees = hasMoreAssignees
        self.imageUrl = imageUrl
        self.lastActiveAt = lastActiveAt
        self.reactionsUrl = reactionsUrl
        self.steps = steps
        self.tags = tags
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.closed = try container.decode(Bool.self, forKey: "closed")
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.golden = try container.decode(Bool.self, forKey: "golden")
        self.hasAttachments = try container.decode(Bool.self, forKey: "hasAttachments")
        self.id = try container.decode(String.self, forKey: "id")
        self.number = try container.decode(Int32.self, forKey: "number")
        self.postponed = try container.decode(Bool.self, forKey: "postponed")
        self.status = try container.decode(CardStatus.self, forKey: "status")
        self.title = try container.decode(String.self, forKey: "title")
        self.url = try container.decode(String.self, forKey: "url")
        self.assignees = try container.decodeIfPresent([User].self, forKey: "assignees")
        self.board = try container.decodeIfPresent(Board.self, forKey: "board")
        self.column = try container.decodeIfPresent(Column.self, forKey: "column")
        self.commentsUrl = try container.decodeIfPresent(String.self, forKey: "commentsUrl")
        self.creator = try container.decodeIfPresent(User.self, forKey: "creator")
        self.description = try container.decodeIfPresent(String.self, forKey: "description")
        self.descriptionHtml = try container.decodeIfPresent(String.self, forKey: "descriptionHtml")
        self.hasMoreAssignees = try container.decodeIfPresent(Bool.self, forKey: "hasMoreAssignees")
        self.imageUrl = try container.decodeIfPresent(String.self, forKey: "imageUrl")
        self.lastActiveAt = try container.decodeWireInstantIfPresent(forKey: "lastActiveAt")
        self.reactionsUrl = try container.decodeIfPresent(String.self, forKey: "reactionsUrl")
        self.steps = try container.decodeIfPresent([Step].self, forKey: "steps")
        self.tags = try container.decodeIfPresent([String].self, forKey: "tags")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encode(self.closed, forKey: "closed")
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.golden, forKey: "golden")
        try container.encode(self.hasAttachments, forKey: "hasAttachments")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.number, forKey: "number")
        try container.encode(self.postponed, forKey: "postponed")
        try container.encode(self.status, forKey: "status")
        try container.encode(self.title, forKey: "title")
        try container.encode(self.url, forKey: "url")
        try container.encodeIfPresent(self.assignees, forKey: "assignees")
        try container.encodeIfPresent(self.board, forKey: "board")
        try container.encodeIfPresent(self.column, forKey: "column")
        try container.encodeIfPresent(self.commentsUrl, forKey: "commentsUrl")
        try container.encodeIfPresent(self.creator, forKey: "creator")
        try container.encodeIfPresent(self.description, forKey: "description")
        try container.encodeIfPresent(self.descriptionHtml, forKey: "descriptionHtml")
        try container.encodeIfPresent(self.hasMoreAssignees, forKey: "hasMoreAssignees")
        try container.encodeIfPresent(self.imageUrl, forKey: "imageUrl")
        try container.encodeWireInstantIfPresent(self.lastActiveAt, forKey: "lastActiveAt")
        try container.encodeIfPresent(self.reactionsUrl, forKey: "reactionsUrl")
        try container.encodeIfPresent(self.steps, forKey: "steps")
        try container.encodeIfPresent(self.tags, forKey: "tags")
    }
}
