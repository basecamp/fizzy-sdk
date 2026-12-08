// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct UpdateBoardInvolvementRequest: Codable, Sendable {
    public let involvement: String

    public init(involvement: String) {
        self.involvement = involvement
    }
}
