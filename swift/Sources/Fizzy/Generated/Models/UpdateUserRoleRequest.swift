// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct UpdateUserRoleRequest: Codable, Sendable {
    public let role: String

    public init(role: String) {
        self.role = role
    }
}
