// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

/// A user's role in the account. Values from fizzy app/models/user/role.rb
/// (`enum :role`).
/// Open: Fizzy can add a value. A value this SDK does not list still decodes,
/// keeps its exact string, and is sent back unchanged.
///
/// An open enum: Fizzy may send a value this SDK does not know yet. It decodes
/// with its raw string, never as an error, and encodes back unchanged. A
/// `switch` over it matches the constants and needs a `default`; `allKnown`
/// lists the values this SDK was generated with.
public struct UserRole: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    /// The wire string.
    public let rawValue: String

    /// Never fails: any string is a value, known or not.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// `owner`
    public static let owner = UserRole(rawValue: "owner")
    /// `admin`
    public static let admin = UserRole(rawValue: "admin")
    /// `member`
    public static let member = UserRole(rawValue: "member")
    /// `system`
    public static let system = UserRole(rawValue: "system")

    /// Every known value, in the order the spec lists them.
    public static let allKnown: [UserRole] = [
        .owner,
        .admin,
        .member,
        .system,
    ]

    /// True for a value in `allKnown`.
    public var isKnown: Bool {
        switch rawValue {
        case "owner", "admin", "member", "system": return true
        default: return false
        }
    }

    /// True for a value outside `allKnown`.
    public var isUnknown: Bool { !isKnown }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
