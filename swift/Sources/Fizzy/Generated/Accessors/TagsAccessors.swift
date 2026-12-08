// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore

extension AccountClient {
    public var tags: TagsService { service("tags") { TagsService(accountClient: self) } }
}

extension FizzyClient {
    public var tags: TagsService { serviceHost.tags }
}
