// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedBoard
@_exported import FizzySharedCard
@_exported import FizzySharedCardRef
@_exported import FizzySharedCardStatus
@_exported import FizzySharedColumn
@_exported import FizzySharedStep
@_exported import FizzySharedUser

extension AccountClient {
    public var cards: CardsService { service("cards") { CardsService(accountClient: self) } }
}

extension FizzyClient {
    public var cards: CardsService { serviceHost.cards }
}
