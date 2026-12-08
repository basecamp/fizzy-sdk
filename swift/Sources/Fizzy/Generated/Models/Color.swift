// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct Color: Codable, Sendable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}
