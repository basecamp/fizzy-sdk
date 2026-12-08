// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedExportStatus
@_exported import FizzySharedUser

extension AccountClient {
    public var users: UsersService { service("users") { UsersService(accountClient: self) } }
}

extension FizzyClient {
    public var users: UsersService { serviceHost.users }
}
