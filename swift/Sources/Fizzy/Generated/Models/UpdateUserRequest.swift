// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedExportStatus
import FizzySharedUser

public struct UpdateUserRequest: Codable, Sendable {
    public var avatar: String?
    public var name: String?

    public init(avatar: String? = nil, name: String? = nil) {
        self.avatar = avatar
        self.name = name
    }
}
