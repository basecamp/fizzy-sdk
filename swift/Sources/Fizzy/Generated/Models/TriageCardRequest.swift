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

public struct TriageCardRequest: Codable, Sendable {
    public let columnId: String

    public init(columnId: String) {
        self.columnId = columnId
    }
}
