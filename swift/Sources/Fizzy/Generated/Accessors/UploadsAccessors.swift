// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedStringMap

extension AccountClient {
    public var uploads: UploadsService { service("uploads") { UploadsService(accountClient: self) } }
}

extension FizzyClient {
    public var uploads: UploadsService { serviceHost.uploads }
}
