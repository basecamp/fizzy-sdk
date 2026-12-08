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

public struct ActivityParticulars: Codable, Sendable {
    public var assigneeIds: [String]?
    public var column: String?
    public var newBoard: String?
    public var newTitle: String?
    public var oldBoard: String?
    public var oldTitle: String?

    public init(
        assigneeIds: [String]? = nil,
        column: String? = nil,
        newBoard: String? = nil,
        newTitle: String? = nil,
        oldBoard: String? = nil,
        oldTitle: String? = nil
    ) {
        self.assigneeIds = assigneeIds
        self.column = column
        self.newBoard = newBoard
        self.newTitle = newTitle
        self.oldBoard = oldBoard
        self.oldTitle = oldTitle
    }
}
