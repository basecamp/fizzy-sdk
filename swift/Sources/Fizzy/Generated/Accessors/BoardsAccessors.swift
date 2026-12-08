// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedBoard
@_exported import FizzySharedUser

extension AccountClient {
    public var boards: BoardsService { service("boards") { BoardsService(accountClient: self) } }
}

extension FizzyClient {
    public var boards: BoardsService { serviceHost.boards }
}
