// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct UpdateAccountSettingsRequest: Codable, Sendable {
    public let name: String

    public init(name: String) {
        self.name = name
    }
}
