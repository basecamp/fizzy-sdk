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

public struct AssignCardRequest: Codable, Sendable {
    public let assigneeId: String

    public init(assigneeId: String) {
        self.assigneeId = assigneeId
    }
}
