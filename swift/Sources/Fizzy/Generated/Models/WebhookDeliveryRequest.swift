// @generated from OpenAPI spec — do not edit directly
import Foundation

public struct WebhookDeliveryRequest: Codable, Sendable {
    public var headers: StringMap?

    public init(headers: StringMap? = nil) {
        self.headers = headers
    }
}
