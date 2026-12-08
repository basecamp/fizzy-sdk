// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct JoinCode: Codable, Sendable {
    public let code: String
    public let url: String
    public var active: Bool?
    public var usageCount: Int?
    public var usageLimit: Int?

    public init(
        code: String,
        url: String,
        active: Bool? = nil,
        usageCount: Int? = nil,
        usageLimit: Int? = nil
    ) {
        self.code = code
        self.url = url
        self.active = active
        self.usageCount = usageCount
        self.usageLimit = usageLimit
    }
}
