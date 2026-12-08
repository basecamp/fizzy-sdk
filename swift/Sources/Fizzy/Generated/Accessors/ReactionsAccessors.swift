// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedUser

extension AccountClient {
    public var reactions: ReactionsService { service("reactions") { ReactionsService(accountClient: self) } }
}

extension FizzyClient {
    public var reactions: ReactionsService { serviceHost.reactions }
}
