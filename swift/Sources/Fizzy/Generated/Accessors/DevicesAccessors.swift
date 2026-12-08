// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore

extension AccountClient {
    public var devices: DevicesService { service("devices") { DevicesService(accountClient: self) } }
}

extension FizzyClient {
    public var devices: DevicesService { serviceHost.devices }
}
