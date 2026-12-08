// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

/// How often notification emails are bundled. Values from fizzy
/// app/models/user/settings.rb (`enum :bundle_email_frequency`).
/// Open: Fizzy can add a value. A value this SDK does not list still decodes,
/// keeps its exact string, and is sent back unchanged.
///
/// An open enum: Fizzy may send a value this SDK does not know yet. It decodes
/// with its raw string, never as an error, and encodes back unchanged. A
/// `switch` over it matches the constants and needs a `default`; `allKnown`
/// lists the values this SDK was generated with.
public struct BundleEmailFrequency: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    /// The wire string.
    public let rawValue: String

    /// Never fails: any string is a value, known or not.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// `never`
    public static let never = BundleEmailFrequency(rawValue: "never")
    /// `every_few_hours`
    public static let everyFewHours = BundleEmailFrequency(rawValue: "every_few_hours")
    /// `daily`
    public static let daily = BundleEmailFrequency(rawValue: "daily")
    /// `weekly`
    public static let weekly = BundleEmailFrequency(rawValue: "weekly")

    /// Every known value, in the order the spec lists them.
    public static let allKnown: [BundleEmailFrequency] = [
        .never,
        .everyFewHours,
        .daily,
        .weekly,
    ]

    /// True for a value in `allKnown`.
    public var isKnown: Bool {
        switch rawValue {
        case "never", "every_few_hours", "daily", "weekly": return true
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
