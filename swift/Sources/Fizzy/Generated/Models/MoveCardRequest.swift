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

public struct MoveCardRequest: Codable, Sendable {
    public let boardId: String

    public init(boardId: String) {
        self.boardId = boardId
    }
}
