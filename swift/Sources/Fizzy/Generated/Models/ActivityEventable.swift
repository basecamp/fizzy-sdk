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

public struct ActivityEventable: Codable, Sendable {
    public let id: String
    public let url: String
    public var assignees: [User]?
    public var board: Board?
    public var body: RichTextBody?
    public var card: CardRef?
    public var closed: Bool?
    public var column: Column?
    public var commentsUrl: String?
    public var createdAt: Date?
    public var creator: User?
    public var description: String?
    public var descriptionHtml: String?
    public var golden: Bool?
    public var hasAttachments: Bool?
    public var hasMoreAssignees: Bool?
    public var imageUrl: String?
    public var lastActiveAt: Date?
    public var number: Int32?
    public var postponed: Bool?
    public var reactionsUrl: String?
    public var status: CardStatus?
    public var steps: [Step]?
    public var tags: [String]?
    public var title: String?
    public var updatedAt: Date?

    public init(
        id: String,
        url: String,
        assignees: [User]? = nil,
        board: Board? = nil,
        body: RichTextBody? = nil,
        card: CardRef? = nil,
        closed: Bool? = nil,
        column: Column? = nil,
        commentsUrl: String? = nil,
        createdAt: Date? = nil,
        creator: User? = nil,
        description: String? = nil,
        descriptionHtml: String? = nil,
        golden: Bool? = nil,
        hasAttachments: Bool? = nil,
        hasMoreAssignees: Bool? = nil,
        imageUrl: String? = nil,
        lastActiveAt: Date? = nil,
        number: Int32? = nil,
        postponed: Bool? = nil,
        reactionsUrl: String? = nil,
        status: CardStatus? = nil,
        steps: [Step]? = nil,
        tags: [String]? = nil,
        title: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.url = url
        self.assignees = assignees
        self.board = board
        self.body = body
        self.card = card
        self.closed = closed
        self.column = column
        self.commentsUrl = commentsUrl
        self.createdAt = createdAt
        self.creator = creator
        self.description = description
        self.descriptionHtml = descriptionHtml
        self.golden = golden
        self.hasAttachments = hasAttachments
        self.hasMoreAssignees = hasMoreAssignees
        self.imageUrl = imageUrl
        self.lastActiveAt = lastActiveAt
        self.number = number
        self.postponed = postponed
        self.reactionsUrl = reactionsUrl
        self.status = status
        self.steps = steps
        self.tags = tags
        self.title = title
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.id = try container.decode(String.self, forKey: "id")
        self.url = try container.decode(String.self, forKey: "url")
        self.assignees = try container.decodeIfPresent([User].self, forKey: "assignees")
        self.board = try container.decodeIfPresent(Board.self, forKey: "board")
        self.body = try container.decodeIfPresent(RichTextBody.self, forKey: "body")
        self.card = try container.decodeIfPresent(CardRef.self, forKey: "card")
        self.closed = try container.decodeIfPresent(Bool.self, forKey: "closed")
        self.column = try container.decodeIfPresent(Column.self, forKey: "column")
        self.commentsUrl = try container.decodeIfPresent(String.self, forKey: "commentsUrl")
        self.createdAt = try container.decodeWireInstantIfPresent(forKey: "createdAt")
        self.creator = try container.decodeIfPresent(User.self, forKey: "creator")
        self.description = try container.decodeIfPresent(String.self, forKey: "description")
        self.descriptionHtml = try container.decodeIfPresent(String.self, forKey: "descriptionHtml")
        self.golden = try container.decodeIfPresent(Bool.self, forKey: "golden")
        self.hasAttachments = try container.decodeIfPresent(Bool.self, forKey: "hasAttachments")
        self.hasMoreAssignees = try container.decodeIfPresent(Bool.self, forKey: "hasMoreAssignees")
        self.imageUrl = try container.decodeIfPresent(String.self, forKey: "imageUrl")
        self.lastActiveAt = try container.decodeWireInstantIfPresent(forKey: "lastActiveAt")
        self.number = try container.decodeIfPresent(Int32.self, forKey: "number")
        self.postponed = try container.decodeIfPresent(Bool.self, forKey: "postponed")
        self.reactionsUrl = try container.decodeIfPresent(String.self, forKey: "reactionsUrl")
        self.status = try container.decodeIfPresent(CardStatus.self, forKey: "status")
        self.steps = try container.decodeIfPresent([Step].self, forKey: "steps")
        self.tags = try container.decodeIfPresent([String].self, forKey: "tags")
        self.title = try container.decodeIfPresent(String.self, forKey: "title")
        self.updatedAt = try container.decodeWireInstantIfPresent(forKey: "updatedAt")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encode(self.id, forKey: "id")
        try container.encode(self.url, forKey: "url")
        try container.encodeIfPresent(self.assignees, forKey: "assignees")
        try container.encodeIfPresent(self.board, forKey: "board")
        try container.encodeIfPresent(self.body, forKey: "body")
        try container.encodeIfPresent(self.card, forKey: "card")
        try container.encodeIfPresent(self.closed, forKey: "closed")
        try container.encodeIfPresent(self.column, forKey: "column")
        try container.encodeIfPresent(self.commentsUrl, forKey: "commentsUrl")
        try container.encodeWireInstantIfPresent(self.createdAt, forKey: "createdAt")
        try container.encodeIfPresent(self.creator, forKey: "creator")
        try container.encodeIfPresent(self.description, forKey: "description")
        try container.encodeIfPresent(self.descriptionHtml, forKey: "descriptionHtml")
        try container.encodeIfPresent(self.golden, forKey: "golden")
        try container.encodeIfPresent(self.hasAttachments, forKey: "hasAttachments")
        try container.encodeIfPresent(self.hasMoreAssignees, forKey: "hasMoreAssignees")
        try container.encodeIfPresent(self.imageUrl, forKey: "imageUrl")
        try container.encodeWireInstantIfPresent(self.lastActiveAt, forKey: "lastActiveAt")
        try container.encodeIfPresent(self.number, forKey: "number")
        try container.encodeIfPresent(self.postponed, forKey: "postponed")
        try container.encodeIfPresent(self.reactionsUrl, forKey: "reactionsUrl")
        try container.encodeIfPresent(self.status, forKey: "status")
        try container.encodeIfPresent(self.steps, forKey: "steps")
        try container.encodeIfPresent(self.tags, forKey: "tags")
        try container.encodeIfPresent(self.title, forKey: "title")
        try container.encodeWireInstantIfPresent(self.updatedAt, forKey: "updatedAt")
    }
}
