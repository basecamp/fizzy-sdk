// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedBoard
@_exported import FizzySharedStringMap
@_exported import FizzySharedUser

extension AccountClient {
    public var webhooks: WebhooksService { service("webhooks") { WebhooksService(accountClient: self) } }
}

extension FizzyClient {
    public var webhooks: WebhooksService { serviceHost.webhooks }
}
