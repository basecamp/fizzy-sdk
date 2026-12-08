// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct AccountSettings: Codable, Sendable {
    public let cardsCount: Int32
    public let createdAt: Date
    public let id: String
    public let name: String
    public var autoPostponePeriodInDays: Int32?

    public init(
        cardsCount: Int32,
        createdAt: Date,
        id: String,
        name: String,
        autoPostponePeriodInDays: Int32? = nil
    ) {
        self.cardsCount = cardsCount
        self.createdAt = createdAt
        self.id = id
        self.name = name
        self.autoPostponePeriodInDays = autoPostponePeriodInDays
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.cardsCount = try container.decode(Int32.self, forKey: "cardsCount")
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.id = try container.decode(String.self, forKey: "id")
        self.name = try container.decode(String.self, forKey: "name")
        self.autoPostponePeriodInDays = try container.decodeIfPresent(Int32.self, forKey: "autoPostponePeriodInDays")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encode(self.cardsCount, forKey: "cardsCount")
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.name, forKey: "name")
        try container.encodeIfPresent(self.autoPostponePeriodInDays, forKey: "autoPostponePeriodInDays")
    }
}
