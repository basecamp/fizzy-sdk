// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedCardStatus
import FizzySharedColumn
import FizzySharedUser

public struct BulkReadNotificationsRequest: Codable, Sendable {
    public var notificationIds: [String]?

    public init(notificationIds: [String]? = nil) {
        self.notificationIds = notificationIds
    }
}
