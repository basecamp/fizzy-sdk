// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedCardRef
@_exported import FizzySharedUser

extension AccountClient {
    public var comments: CommentsService { service("comments") { CommentsService(accountClient: self) } }
}

extension FizzyClient {
    public var comments: CommentsService { serviceHost.comments }
}
