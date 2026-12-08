import Foundation

// URL resolution (spec/url-resolution.md), ported from go/pkg/fizzy/resolve.go.
//
// `AccountClient.resolveURL(_:origins:)` answers one question about a Fizzy URL
// from outside the program (a pasted card link, a notification's target, a
// `url` in a response): which modeled read does it address? It is offline and
// never guesses. The paths it knows come from the generated route table
// (ResourceRoutes.generated.swift, emitted from the spec's
// @fizzyResourceRoute traits); this file is only the matching algorithm. It
// sends nothing, reads nothing and calls no hook.

/// The result of `AccountClient.resolveURL(_:origins:)`. Every outcome is a
/// value; only a malformed `origins` argument throws.
public enum ResolvedURL: Sendable, Hashable {
    /// The URL addresses a modeled read.
    case resource(ResourceRef)
    /// An address in an account other than this client's. Route it to that
    /// account's client rather than reading it with this one.
    case otherAccount(accountId: String)
    /// This client's Fizzy, but no modeled read. `accountId` is set when the
    /// path named this client's account.
    case unrecognized(accountId: String?)
    /// Not one of this client's Fizzy origins.
    case foreign
    /// Not a URL the resolver will read.
    case invalid
}

/// A modeled read and the ids it takes. It is the address the URL spells, not
/// a promise that the record exists: the read finds out.
public struct ResourceRef: Sendable, Hashable {
    /// The resource the URL names.
    public let kind: ResourceKind
    /// The generated operation id, e.g. `"GetCard"`.
    public let operation: String
    /// The account the path names, in decimal with no leading zeros, as Fizzy
    /// writes its slug.
    public let accountId: String
    /// The operation's path labels other than `accountId`, in the operation's
    /// order, named as the operation names them.
    public let params: [ResourceParam]
    /// The comment a card page was opened scrolled to (`#comment_<id>`): an
    /// unverified comment id, which `comments.get` reads with the card's
    /// number. `nil` when the URL has none.
    public let anchor: String?

    /// The value of the label `name`, or `nil` when the reference has none.
    public func param(_ name: String) -> ResourceParam.Value? {
        params.first { $0.name == name }?.value
    }

    /// The integer label `name` (a card number), as the generated methods take it.
    public func int(_ name: String) -> Int? {
        if case .int(let value)? = param(name) { value } else { nil }
    }

    /// The id label `name` (a Fizzy id), as the generated methods take it.
    public func id(_ name: String) -> String? {
        if case .id(let value)? = param(name) { value } else { nil }
    }
}

/// One label of a `ResourceRef`.
public struct ResourceParam: Sendable, Hashable {
    /// A label's value in the type the generated service method takes.
    public enum Value: Sendable, Hashable {
        /// An integer label: a card number.
        case int(Int)
        /// An id label: a Fizzy record id.
        case id(String)
    }

    /// The label's name, e.g. `"cardNumber"`.
    public let name: String
    /// The label's value.
    public let value: Value
}

/// One path label of a route (emitted into ResourceRoutes.generated.swift).
struct ResourceLabel: Sendable {
    enum LabelType: Sendable {
        /// A Fizzy id.
        case id
        /// An integer from 1 to `max`.
        case integer(max: Int)
    }

    let name: String
    let type: LabelType
}

/// One kind's read and the paths that address it (emitted into
/// ResourceRoutes.generated.swift).
struct ResourceRoute: Sendable {
    let kind: ResourceKind
    let operation: String
    let labels: [ResourceLabel]
    let paths: [String]
}

extension FizzyClient {
    /// A client bound to one Fizzy account, for the calls that need to know
    /// which account they serve, such as `AccountClient.resolveURL(_:origins:)`.
    /// Each call returns a new `AccountClient` sharing this client's HTTP stack.
    ///
    /// - Parameter accountId: The account's id, as it appears in Fizzy's URLs.
    ///   Must not be empty.
    public func forAccount(_ accountId: String) -> AccountClient {
        precondition(!accountId.isEmpty, "forAccount requires an account id")
        return AccountClient(client: self, accountId: accountId)
    }
}

extension AccountClient {
    /// Resolves `url` to the modeled read it addresses, by
    /// spec/url-resolution.md's algorithm.
    ///
    /// URLs on the base URL's origin, its origin family (hosted Fizzy's
    /// `app.fizzy.do` and `fizzy.do` accept each other), and `origins` count
    /// as this client's Fizzy. A URL for another account is `.otherAccount`;
    /// an account client made without an account id (or with one that is not
    /// a decimal number) sees every account path that way.
    ///
    /// - Parameters:
    ///   - url: The URL as written; nothing repairs or decodes it.
    ///   - origins: Further origins to accept, e.g. a development or staging
    ///     Fizzy. Each must be a scheme and an authority with no path, and use
    ///     https unless its host is localhost (`localhost`, a `.localhost`
    ///     name, `127.0.0.1`).
    /// - Throws: `FizzyError.usage` for a malformed origin, before `url` is read.
    public func resolveURL(_ url: String, origins: [String] = []) throws -> ResolvedURL {
        let accepted = try URLResolver.acceptedOrigins(baseURL: baseURL, extra: origins)
        return URLResolver.resolve(url, accepted: accepted, accountId: accountId ?? "")
    }
}

/// The matching algorithm. Works on the string's UTF-8 bytes, as written.
enum URLResolver {
    /// The length of every id Fizzy writes: a UUID in base 36, padded to 25
    /// (lib/rails_ext/active_record_uuid_type.rb BASE36_LENGTH).
    static let fizzyIDLength = 25

    // MARK: acceptedOrigins

    /// The algorithm's acceptedOrigins: the base URL's origin, its origin
    /// family, and the caller's origins, each validated.
    static func acceptedOrigins(baseURL: String, extra: [String]) throws -> Set<String> {
        var accepted = Set<String>()
        if let base = URL(string: baseURL), let host = base.host, !host.isEmpty {
            let origin = originKey(scheme: base.scheme ?? "", host: host, port: base.port)
            accepted.insert(origin)
            for family in resourceOriginFamilies where family.contains(where: { memberKey($0) == origin }) {
                for member in family {
                    if let key = memberKey(member) { accepted.insert(key) }
                }
            }
        }
        for raw in extra {
            guard let parts = splitAuthority(raw), parts.rest.isEmpty || parts.rest == [slash], !hasForbiddenByte(raw) else {
                throw FizzyError.usage(
                    message: "resolver origin refused: it is not a scheme and authority with no path",
                    hint: "Pass an origin such as https://fizzy.example.com")
            }
            if parts.scheme != "https" && !HTTPClient.isLoopbackHost(parts.host) {
                throw FizzyError.usage(
                    message: "resolver origin refused: plain http is allowed only for localhost",
                    hint: "Use https:// for the origin. HTTP is only allowed for localhost.")
            }
            accepted.insert(originKey(scheme: parts.scheme, host: parts.host, port: parts.port))
        }
        return accepted
    }

    private static func memberKey(_ member: String) -> String? {
        guard let url = URL(string: member), let host = url.host else { return nil }
        return originKey(scheme: url.scheme ?? "", host: host, port: url.port)
    }

    /// An origin with its scheme and host lowercased and its port always written.
    static func originKey(scheme: String, host: String, port: Int?) -> String {
        let scheme = scheme.lowercased()
        let port = port.map(String.init) ?? ["https": "443", "http": "80"][scheme] ?? ""
        return "\(scheme)://\(host.lowercased()):\(port)"
    }

    // MARK: Bytes

    private static let slash = UInt8(ascii: "/")
    private static let percent = UInt8(ascii: "%")

    static func hasForbiddenByte(_ s: String) -> Bool {
        s.utf8.contains { $0 <= 0x20 || $0 >= 0x7f || $0 == UInt8(ascii: "\\") }
    }

    private static func lower(_ b: UInt8) -> UInt8 {
        b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") ? b | 0x20 : b
    }

    private static func isDigit(_ b: UInt8) -> Bool {
        b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9")
    }

    private static func isHexDigit(_ b: UInt8) -> Bool {
        isDigit(b) || (lower(b) >= UInt8(ascii: "a") && lower(b) <= UInt8(ascii: "f"))
    }

    /// An ASCII letter, digit or hyphen.
    private static func isLDH(_ b: UInt8) -> Bool {
        let l = lower(b)
        return (l >= UInt8(ascii: "a") && l <= UInt8(ascii: "z")) || isDigit(b) || b == UInt8(ascii: "-")
    }

    static func isDigits<S: Sequence>(_ s: S) -> Bool where S.Element == UInt8 {
        var any = false
        for b in s {
            guard isDigit(b) else { return false }
            any = true
        }
        return any
    }

    private static func string<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        String(decoding: Array(bytes), as: UTF8.self)
    }

    private static func trimLeadingZeros(_ s: String) -> String {
        String(s.drop { $0 == "0" })
    }

    // MARK: Step 1b

    struct Authority {
        let scheme: String
        let host: String
        let port: Int?
        let rest: [UInt8]
    }

    /// Step 1b: the scheme, the host and optional port of a string as written,
    /// and what follows the authority.
    static func splitAuthority(_ s: String) -> Authority? {
        let bytes = Array(s.utf8)
        func hasPrefix(_ prefix: String) -> Bool {
            let p = Array(prefix.utf8)
            return bytes.count >= p.count && zip(bytes, p).allSatisfy { lower($0) == $1 }
        }
        let scheme: String
        var rest: ArraySlice<UInt8>
        if hasPrefix("https://") {
            scheme = "https"
            rest = bytes[8...]
        } else if hasPrefix("http://") {
            scheme = "http"
            rest = bytes[7...]
        } else {
            return nil
        }
        var authority = rest
        if let i = rest.firstIndex(where: { $0 == slash || $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#") }) {
            authority = rest[..<i]
            rest = rest[i...]
        } else {
            rest = []
        }
        var host = authority
        var port: Int?
        if let i = authority.firstIndex(of: UInt8(ascii: ":")) {
            host = authority[..<i]
            let digits = authority[(i + 1)...]
            guard let p = validPort(digits) else { return nil }
            port = p
        }
        guard validHost(host) else { return nil }
        return Authority(scheme: scheme, host: string(host), port: port, rest: Array(rest))
    }

    private static func validPort(_ p: ArraySlice<UInt8>) -> Int? {
        guard p.count >= 1, p.count <= 5, isDigits(p), let n = Int(string(p)), n >= 1, n <= 65535 else { return nil }
        return n
    }

    private static func validHost(_ h: ArraySlice<UInt8>) -> Bool {
        guard !h.isEmpty else { return false }
        for label in h.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false) {
            guard let first = label.first, let last = label.last,
                  first != UInt8(ascii: "-"), last != UInt8(ascii: "-"),
                  label.allSatisfy(isLDH) else { return false }
        }
        return true
    }

    // MARK: Steps 1 to 8

    static func resolve(_ raw: String, accepted: Set<String>, accountId: String) -> ResolvedURL {
        // Step 1.
        guard !hasForbiddenByte(raw), let parts = splitAuthority(raw) else { return .invalid }
        var path = parts.rest[...]
        var fragment: ArraySlice<UInt8> = []
        if let i = path.firstIndex(of: UInt8(ascii: "#")) {
            fragment = path[(i + 1)...]
            path = path[..<i]
        }
        if let i = path.firstIndex(of: UInt8(ascii: "?")) {
            path = path[..<i]
        }
        let pathBytes = Array(path)
        for (i, b) in pathBytes.enumerated() where b == percent {
            guard i + 2 < pathBytes.count, isHexDigit(pathBytes[i + 1]), isHexDigit(pathBytes[i + 2]) else { return .invalid }
        }

        // Step 2.
        guard accepted.contains(originKey(scheme: parts.scheme, host: parts.host, port: parts.port)) else { return .foreign }

        // Step 3.
        var pathString = string(pathBytes)
        if pathString.isEmpty || pathString == "/" { return .unrecognized(accountId: nil) }
        if pathString.hasSuffix("/") { pathString.removeLast() }
        let segments = pathString.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for segment in segments {
            let lowered = segment.lowercased()
            let dots = lowered.replacingOccurrences(of: "%2e", with: ".")
            if segment.isEmpty || dots == "." || dots == ".." || lowered.contains("%2f") || lowered.contains("%5c") {
                return .invalid
            }
        }

        // Step 4: Fizzy's AccountSlug reads any digit run and writes it with to_s.
        let slug = segments[0]
        guard isDigits(slug.utf8) else { return .unrecognized(accountId: nil) }
        let account = trimLeadingZeros(slug)
        if account.isEmpty { return .unrecognized(accountId: nil) }
        if !isDigits(accountId.utf8) || account != trimLeadingZeros(accountId) {
            return .otherAccount(accountId: account)
        }

        // Step 5.
        var rest = Array(segments.dropFirst())
        if let last = rest.last, last.hasSuffix(".json") {
            rest[rest.count - 1] = String(last.dropLast(5))
        }

        // Step 6.
        for route in resourceRoutes {
            for pattern in route.paths {
                guard let values = match(pattern, rest, route.labels) else { continue }
                let params = route.labels.map { ResourceParam(name: $0.name, value: values[$0.name]!) }
                // Step 7.
                var anchor: String?
                let prefix = Array("comment_".utf8)
                if fragment.starts(with: prefix) {
                    let id = string(fragment.dropFirst(prefix.count))
                    if isFizzyID(id) { anchor = id }
                }
                // Step 8.
                return .resource(ResourceRef(
                    kind: route.kind, operation: route.operation, accountId: account, params: params, anchor: anchor))
            }
        }
        return .unrecognized(accountId: account)
    }

    /// Matches segments against one table path (step 6), returning each
    /// label's value by name.
    private static func match(_ pattern: String, _ segments: [String], _ labels: [ResourceLabel]) -> [String: ResourceParam.Value]? {
        let parts = pattern.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == segments.count else { return nil }
        var values: [String: ResourceParam.Value] = [:]
        for (part, segment) in zip(parts, segments) {
            guard part.hasPrefix("{") else {
                guard part == segment else { return nil }
                continue
            }
            let name = String(part.dropFirst().dropLast())
            guard let label = labels.first(where: { $0.name == name }) else { return nil }
            switch label.type {
            case .id:
                guard isFizzyID(segment) else { return nil }
                values[name] = .id(segment)
            case .integer(let max):
                guard let n = resolvedInt(segment, max: max) else { return nil }
                values[name] = .int(n)
            }
        }
        return values
    }

    /// Reads an integer label: ASCII digits, no leading zero, 1 to max.
    static func resolvedInt(_ s: String, max: Int) -> Int? {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty, bytes.count <= 19, bytes[0] != UInt8(ascii: "0"), isDigits(bytes),
              let n = Int(s), n <= max else { return nil }
        return n
    }

    /// Reads an id label: exactly 25 characters of [0-9a-z].
    static func isFizzyID(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        return bytes.count == fizzyIDLength
            && bytes.allSatisfy { isDigit($0) || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z")) }
    }
}
