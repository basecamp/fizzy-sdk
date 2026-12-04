import Foundation

/// The one token a fixture header value may carry, anywhere in it: the runner's
/// second mock origin (scheme, host and port, no trailing slash).
public let foreignOriginToken = "{{foreignOrigin}}"

/// A header value that still carries a `{{` once `{{foreignOrigin}}` is
/// replaced: a fixture error, never a literal.
public struct UnrecognisedHeaderToken: Error, CustomStringConvertible {
    public let header: String
    public let value: String

    public var description: String {
        "fixture error: header \(header) carries an unrecognised token in \"\(value)\"; only \(foreignOriginToken) is defined (conformance/schema.json)"
    }
}

/// Replaces `{{foreignOrigin}}` anywhere in a response header value with the
/// foreign origin. Any other `{{` left behind, closed or not, throws: a typo'd
/// token served as written would resolve as a same-origin path, and a case
/// counting foreign requests would pass having never named the foreign origin.
public func resolveHeaderValue(_ value: String, header: String, foreignOrigin: String) throws -> String {
    let resolved = value.replacingOccurrences(of: foreignOriginToken, with: foreignOrigin)
    if resolved.contains("{{") {
        throw UnrecognisedHeaderToken(header: header, value: value)
    }
    return resolved
}

/// Whether two URLs share an origin: scheme and host compared without case, and
/// the port with the scheme's default filled in.
public func sameOrigin(_ a: URL, _ b: URL) -> Bool {
    func port(_ url: URL) -> Int? {
        url.port ?? ["https": 443, "http": 80][url.scheme?.lowercased() ?? ""]
    }
    return a.scheme?.lowercased() == b.scheme?.lowercased()
        && a.host?.lowercased() == b.host?.lowercased()
        && port(a) == port(b)
}

/// What a `foreignRequestCount` assertion bounds the foreign origin's requests by.
public enum ForeignRequestBound: Equatable, Sendable {
    /// `expected`: exactly this many.
    case exactly(Int)
    /// `max`, with no `expected`: at most this many.
    case atMost(Int)
}

/// The `foreignRequestCount` contract: nil when `count` satisfies `bound`,
/// else the failure message.
public func checkForeignRequestCount(_ count: Int, _ bound: ForeignRequestBound) -> String? {
    switch bound {
    case .exactly(let expected) where count != expected:
        "Expected \(expected) requests to the foreign origin, got \(count)"
    case .atMost(let max) where count > max:
        "Expected at most \(max) requests to the foreign origin, got \(count)"
    default:
        nil
    }
}
