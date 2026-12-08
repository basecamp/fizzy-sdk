// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedStringMap
import FizzySharedUser

public struct WebhookDeliveryRequest: Codable, Sendable {
    public var headers: StringMap?

    public init(headers: StringMap? = nil) {
        self.headers = headers
    }
}
