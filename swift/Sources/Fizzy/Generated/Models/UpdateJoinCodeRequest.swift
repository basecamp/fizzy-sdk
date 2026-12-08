// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct UpdateJoinCodeRequest: Codable, Sendable {
    public let usageLimit: Int

    public init(usageLimit: Int) {
        self.usageLimit = usageLimit
    }
}
