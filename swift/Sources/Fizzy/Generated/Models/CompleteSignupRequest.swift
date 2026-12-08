// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct CompleteSignupRequest: Codable, Sendable {
    public let fullName: String

    public init(fullName: String) {
        self.fullName = fullName
    }
}
