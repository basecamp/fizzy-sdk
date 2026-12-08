// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedBoard
@_exported import FizzySharedCard
@_exported import FizzySharedCardStatus
@_exported import FizzySharedColumn
@_exported import FizzySharedStep
@_exported import FizzySharedUser

extension AccountClient {
    public var pins: PinsService { service("pins") { PinsService(accountClient: self) } }
}

extension FizzyClient {
    public var pins: PinsService { serviceHost.pins }
}
