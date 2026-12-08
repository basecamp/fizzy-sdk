// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore

/// An export's progress. Values from fizzy app/models/export.rb
/// (`enum :status`), shared by Account::Export and User::DataExport.
/// Open: Fizzy can add a value. A value this SDK does not list still decodes,
/// keeps its exact string, and is sent back unchanged.
///
/// An open enum: Fizzy may send a value this SDK does not know yet. It decodes
/// with its raw string, never as an error, and encodes back unchanged. A
/// `switch` over it matches the constants and needs a `default`; `allKnown`
/// lists the values this SDK was generated with.
public struct ExportStatus: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    /// The wire string.
    public let rawValue: String

    /// Never fails: any string is a value, known or not.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// `pending`
    public static let pending = ExportStatus(rawValue: "pending")
    /// `processing`
    public static let processing = ExportStatus(rawValue: "processing")
    /// `completed`
    public static let completed = ExportStatus(rawValue: "completed")
    /// `failed`
    public static let failed = ExportStatus(rawValue: "failed")

    /// Every known value, in the order the spec lists them.
    public static let allKnown: [ExportStatus] = [
        .pending,
        .processing,
        .completed,
        .failed,
    ]

    /// True for a value in `allKnown`.
    public var isKnown: Bool {
        switch rawValue {
        case "pending", "processing", "completed", "failed": return true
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
