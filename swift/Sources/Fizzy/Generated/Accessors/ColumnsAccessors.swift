// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedColumn

extension AccountClient {
    public var columns: ColumnsService { service("columns") { ColumnsService(accountClient: self) } }
}

extension FizzyClient {
    public var columns: ColumnsService { serviceHost.columns }
}
