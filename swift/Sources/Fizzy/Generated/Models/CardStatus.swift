// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

/// A card's publication state. Values from fizzy app/models/card/statuses.rb
/// (`enum :status`). Whether a card is closed or postponed is its `closed` and
/// `postponed` flags, not this field.
/// Open: Fizzy can add a value. A value this SDK does not list still decodes,
/// keeps its exact string, and is sent back unchanged.
///
/// An open enum: Fizzy may send a value this SDK does not know yet. It decodes
/// with its raw string, never as an error, and encodes back unchanged. A
/// `switch` over it matches the constants and needs a `default`; `allKnown`
/// lists the values this SDK was generated with.
public struct CardStatus: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    /// The wire string.
    public let rawValue: String

    /// Never fails: any string is a value, known or not.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// `drafted`
    public static let drafted = CardStatus(rawValue: "drafted")
    /// `published`
    public static let published = CardStatus(rawValue: "published")

    /// Every known value, in the order the spec lists them.
    public static let allKnown: [CardStatus] = [
        .drafted,
        .published,
    ]

    /// True for a value in `allKnown`.
    public var isKnown: Bool {
        switch rawValue {
        case "drafted", "published": return true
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
