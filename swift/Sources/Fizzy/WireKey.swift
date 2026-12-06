import Foundation

/// The one `CodingKey` every generated model with explicit coding uses, written
/// as a string literal (`forKey: "createdAt"`), instead of a `CodingKeys` enum
/// per model. Keys are the camelCase member names: the SDK's coders map them to
/// and from the snake_case wire keys (`.convertFromSnakeCase`,
/// `.convertToSnakeCase`), as they do for synthesized coding.
package struct WireKey: CodingKey, ExpressibleByStringLiteral, Sendable {
    package let stringValue: String

    package init(stringValue: String) {
        self.stringValue = stringValue
    }

    package init(stringLiteral value: String) {
        self.stringValue = value
    }

    package var intValue: Int? { nil }

    package init?(intValue: Int) {
        nil
    }
}
