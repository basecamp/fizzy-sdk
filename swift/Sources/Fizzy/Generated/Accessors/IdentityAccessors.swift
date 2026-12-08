// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedUser

extension AccountClient {
    public var identity: IdentityService { service("identity") { IdentityService(accountClient: self) } }
}

extension FizzyClient {
    public var identity: IdentityService { serviceHost.identity }
}
