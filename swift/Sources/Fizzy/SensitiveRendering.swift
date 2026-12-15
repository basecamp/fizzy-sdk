import Foundation

/// The stand-in a redacted member renders as: `[REDACTED]`.
///
/// basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted": a model or
/// request member whose `x-fizzy-sensitive` carries `bearer: true` (an access
/// or session token, a magic-link code, a webhook's signing secret, a push
/// token or key) renders as this in `print`, string interpolation,
/// `String(reflecting:)` and `dump`. The member itself keeps its type and
/// value, so reading it, encoding it and comparing it are unchanged.
public struct RedactedValue: CustomStringConvertible, CustomDebugStringConvertible, Sendable {
    public init() {}
    public var description: String { "[REDACTED]" }
    public var debugDescription: String { "[REDACTED]" }
}

/// A credential a holder keeps (`StaticTokenProvider`'s token, an auth
/// strategy's token provider), so the holder renders it as [REDACTED] through
/// Swift's default rendering of its members: `print` and interpolation
/// debug-print each member, and `dump` prints a member with no children as
/// its debug description. Internal, so its conformances cost an app linking
/// core no exported symbol.
struct Redacted<Value: Sendable>: Sendable, CustomDebugStringConvertible, CustomReflectable {
    let value: Value
    var debugDescription: String { "[REDACTED]" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What generated models use to render their redacted members.
public enum SensitiveRendering {
    /// A required redacted member's mirror child. An empty one renders as
    /// itself, as Rust's SensitiveString does: whether it is set is not the
    /// secret.
    public static func child(_ value: String) -> Any {
        value.isEmpty ? value as Any : RedactedValue() as Any
    }

    /// An optional redacted member's mirror child: nil and empty render as
    /// themselves.
    public static func child(_ value: String?) -> Any {
        guard let value else { return Optional<String>.none as Any }
        return value.isEmpty ? Optional(value) as Any : Optional(RedactedValue()) as Any
    }

    /// The type as Swift prints a struct, `Name(a: 1, b: "x")`, from its
    /// redacting mirror.
    public static func describe(_ typeName: String, _ mirror: Mirror) -> String {
        let members = mirror.children.map { "\($0.label ?? "_"): \(String(reflecting: $0.value))" }
        return "\(typeName)(\(members.joined(separator: ", ")))"
    }
}
