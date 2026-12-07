// @generated from OpenAPI spec — do not edit directly
import Foundation

public struct WebhookDeliveryResponse: Codable, Sendable {
    public var code: Int32?
    public var error: String?

    public init(code: Int32? = nil, error: String? = nil) {
        self.code = code
        self.error = error
    }
}
