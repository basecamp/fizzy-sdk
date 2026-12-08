// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

public struct CreateSessionRequest: Codable, Sendable {
    public let emailAddress: String

    public init(emailAddress: String) {
        self.emailAddress = emailAddress
    }
}
