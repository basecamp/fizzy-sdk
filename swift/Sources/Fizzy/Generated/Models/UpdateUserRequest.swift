// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedExportStatus
import FizzySharedUser

public struct UpdateUserRequest: Codable, Sendable {
    public let name: String

    public init(name: String) {
        self.name = name
    }
}
