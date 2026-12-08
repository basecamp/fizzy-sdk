// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct NotificationSettings: Codable, Sendable {
    public let bundleEmailFrequency: BundleEmailFrequency

    public init(bundleEmailFrequency: BundleEmailFrequency) {
        self.bundleEmailFrequency = bundleEmailFrequency
    }
}
