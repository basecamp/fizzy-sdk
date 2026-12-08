// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct UpdateNotificationSettingsRequest: Codable, Sendable {
    public let bundleEmailFrequency: String

    public init(bundleEmailFrequency: String) {
        self.bundleEmailFrequency = bundleEmailFrequency
    }
}
