// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedStringMap
import FizzySharedUser

public struct WebhookDelivery: Codable, Sendable {
    public let createdAt: Date
    public let id: String
    public let state: WebhookDeliveryState
    public let updatedAt: Date
    public var event: WebhookDeliveryEvent?
    public var request: WebhookDeliveryRequest?
    public var response: WebhookDeliveryResponse?

    public init(
        createdAt: Date,
        id: String,
        state: WebhookDeliveryState,
        updatedAt: Date,
        event: WebhookDeliveryEvent? = nil,
        request: WebhookDeliveryRequest? = nil,
        response: WebhookDeliveryResponse? = nil
    ) {
        self.createdAt = createdAt
        self.id = id
        self.state = state
        self.updatedAt = updatedAt
        self.event = event
        self.request = request
        self.response = response
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.id = try container.decode(String.self, forKey: "id")
        self.state = try container.decode(WebhookDeliveryState.self, forKey: "state")
        self.updatedAt = try container.decodeWireInstant(forKey: "updatedAt")
        self.event = try container.decodeIfPresent(WebhookDeliveryEvent.self, forKey: "event")
        self.request = try container.decodeIfPresent(WebhookDeliveryRequest.self, forKey: "request")
        self.response = try container.decodeIfPresent(WebhookDeliveryResponse.self, forKey: "response")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.state, forKey: "state")
        try container.encodeWireInstant(self.updatedAt, forKey: "updatedAt")
        try container.encodeIfPresent(self.event, forKey: "event")
        try container.encodeIfPresent(self.request, forKey: "request")
        try container.encodeIfPresent(self.response, forKey: "response")
    }
}
