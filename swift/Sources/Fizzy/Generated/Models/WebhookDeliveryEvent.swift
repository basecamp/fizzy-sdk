// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedStringMap
import FizzySharedUser

public struct WebhookDeliveryEvent: Codable, Sendable {
    public let action: String
    public let createdAt: Date
    public let id: String
    public var creator: WebhookDeliveryEventCreator?
    public var eventable: WebhookDeliveryEventEventable?

    public init(
        action: String,
        createdAt: Date,
        id: String,
        creator: WebhookDeliveryEventCreator? = nil,
        eventable: WebhookDeliveryEventEventable? = nil
    ) {
        self.action = action
        self.createdAt = createdAt
        self.id = id
        self.creator = creator
        self.eventable = eventable
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.action = try container.decode(String.self, forKey: "action")
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.id = try container.decode(String.self, forKey: "id")
        self.creator = try container.decodeIfPresent(WebhookDeliveryEventCreator.self, forKey: "creator")
        self.eventable = try container.decodeIfPresent(WebhookDeliveryEventEventable.self, forKey: "eventable")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encode(self.action, forKey: "action")
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.id, forKey: "id")
        try container.encodeIfPresent(self.creator, forKey: "creator")
        try container.encodeIfPresent(self.eventable, forKey: "eventable")
    }
}
