// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedCardStatus
@_exported import FizzySharedColumn
@_exported import FizzySharedUser

extension AccountClient {
    public var notifications: NotificationsService { service("notifications") { NotificationsService(accountClient: self) } }
}

extension FizzyClient {
    public var notifications: NotificationsService { serviceHost.notifications }
}
