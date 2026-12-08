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

public struct TagCardRequest: Codable, Sendable {
    public let tagTitle: String

    public init(tagTitle: String) {
        self.tagTitle = tagTitle
    }
}
