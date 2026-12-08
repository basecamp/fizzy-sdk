// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedBoard
@_exported import FizzySharedExportStatus
@_exported import FizzySharedUser

extension AccountClient {
    public var miscellaneous: MiscellaneousService { service("miscellaneous") { MiscellaneousService(accountClient: self) } }
}

extension FizzyClient {
    public var miscellaneous: MiscellaneousService { serviceHost.miscellaneous }
}
