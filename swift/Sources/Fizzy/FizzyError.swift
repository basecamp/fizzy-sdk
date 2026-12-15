import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Structured error type for Fizzy API errors.
///
/// Uses an enum with associated values for exhaustive `switch` matching.
/// Each case carries context-specific metadata (message, hint, status codes, etc.).
///
/// ```swift
/// do {
///     let card = try await client.cards.get(boardId: 1, cardId: 2)
/// } catch let error as FizzyError {
///     switch error {
///     case .notFound(let message, _, _):
///         print("Not found: \(message)")
///     case .rateLimit(_, let retryAfter, _, _):
///         if let seconds = retryAfter {
///             try await Task.sleep(for: .seconds(seconds))
///         }
///     default:
///         print(error.localizedDescription)
///     }
/// }
/// ```
public enum FizzyError: Error, Sendable, LocalizedError {
    /// Authentication required (HTTP 401).
    case auth(message: String, hint: String?, requestId: String?)

    /// Access denied (HTTP 403).
    case forbidden(message: String, hint: String?, requestId: String?)

    /// Resource not found (HTTP 404).
    case notFound(message: String, hint: String?, requestId: String?)

    /// Rate limit exceeded (HTTP 429). Retryable.
    case rateLimit(message: String, retryAfterSeconds: Int?, hint: String?, requestId: String?)

    /// Network connectivity error. Retryable.
    case network(message: String, cause: (any Error & Sendable)?)

    /// Server or API error (typically 5xx).
    case api(message: String, httpStatus: Int?, hint: String?, requestId: String?)

    /// Validation error (HTTP 400, 422). `body` is the response body of a 422
    /// (see `FizzyError.body`); nil for a 400.
    case validation(message: String, httpStatus: Int, hint: String?, requestId: String?, body: String? = nil)

    /// Multiple matches found for a name or identifier.
    case ambiguous(resource: String, matches: [String], hint: String?)

    /// Client usage error (invalid arguments, bad configuration).
    case usage(message: String, hint: String?)

    /// A cache-only read found nothing stored (conformance code `cache_miss`):
    /// a request executor's `ExecutorError.cacheMiss` (`httpStatus` nil), or
    /// a 504 answering a request that carried `Cache-Control: only-if-cached`
    /// (`httpStatus` 504). Not retryable: the same read misses again until
    /// something stores the response, and the SDK never resends it.
    case cacheMiss(message: String, httpStatus: Int?)

    // MARK: - Computed Properties

    /// Whether this error can be retried.
    public var isRetryable: Bool {
        switch self {
        case .rateLimit: true
        case .network: true
        case .api(_, let status, _, _): status.map { $0 >= 500 } ?? false
        case .ambiguous: false
        default: false
        }
    }

    /// The HTTP status code, if applicable.
    public var httpStatusCode: Int? {
        switch self {
        case .auth: 401
        case .forbidden: 403
        case .notFound: 404
        case .rateLimit: 429
        case .validation(_, let status, _, _, _): status
        case .api(_, let status, _, _): status
        case .ambiguous: nil
        case .network: nil
        case .usage: nil
        case .cacheMiss(_, let status): status
        }
    }

    /// Exit code for CLI applications, matching Go/TS conventions.
    public var exitCode: Int {
        switch self {
        case .usage: 1
        case .notFound: 2
        case .auth: 3
        case .forbidden: 4
        case .rateLimit: 5
        case .network: 6
        case .api: 7
        case .ambiguous: 8
        case .validation: 9
        case .cacheMiss: 11
        }
    }

    /// User-friendly hint for resolving the error.
    public var hint: String? {
        switch self {
        case .auth(_, let hint, _): hint
        case .forbidden(_, let hint, _): hint
        case .notFound(_, let hint, _): hint
        case .rateLimit(_, _, let hint, _): hint
        case .network: "Check your network connection"
        case .api(_, _, let hint, _): hint
        case .ambiguous(_, _, let hint): hint
        case .validation(_, _, let hint, _, _): hint
        case .usage(_, let hint): hint
        case .cacheMiss: "Nothing is stored for this read; send it without only-if-cached to fetch it"
        }
    }

    /// The error message.
    public var message: String {
        switch self {
        case .auth(let msg, _, _): msg
        case .forbidden(let msg, _, _): msg
        case .notFound(let msg, _, _): msg
        case .rateLimit(let msg, _, _, _): msg
        case .network(let msg, _): msg
        case .api(let msg, _, _, _): msg
        case .ambiguous(let resource, _, _): "Ambiguous \(resource)"
        case .validation(let msg, _, _, _, _): msg
        case .usage(let msg, _): msg
        case .cacheMiss(let msg, _): msg
        }
    }

    /// Server request ID for debugging.
    public var requestId: String? {
        switch self {
        case .auth(_, _, let id): id
        case .forbidden(_, _, let id): id
        case .notFound(_, _, let id): id
        case .rateLimit(_, _, _, let id): id
        case .api(_, _, _, let id): id
        case .ambiguous: nil
        case .validation(_, _, _, let id, _): id
        case .network: nil
        case .usage: nil
        case .cacheMiss: nil
        }
    }

    /// The response body of a 422: Fizzy describes the fields it objected to
    /// there, as Rails' `{"field": ["message", ...]}`. Nil for every other
    /// error, and for a 422 with an empty or non-UTF-8 body.
    public var body: String? {
        switch self {
        case .validation(_, _, _, _, let body): body
        default: nil
        }
    }

    // MARK: - LocalizedError

    public var errorDescription: String? {
        if let hint {
            return "\(message): \(hint)"
        }
        return message
    }

    // MARK: - Rendering

    /// The case name and its members, as Swift's default rendering would
    /// show them, except a 422's body: it renders as its size, never its
    /// text. A body is the server's reply to what was sent, and a rejected
    /// write can echo a bearer value back (a device token, a magic-link code);
    /// basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted" holds every
    /// rendering of an error a hook receives to carry none. `body` keeps the
    /// text for a caller who reads it.
    private var rendering: (name: String, members: [(label: String, value: Any)]) {
        switch self {
        case .auth(let message, let hint, let requestId):
            ("auth", [("message", message), ("hint", hint as Any), ("requestId", requestId as Any)])
        case .forbidden(let message, let hint, let requestId):
            ("forbidden", [("message", message), ("hint", hint as Any), ("requestId", requestId as Any)])
        case .notFound(let message, let hint, let requestId):
            ("notFound", [("message", message), ("hint", hint as Any), ("requestId", requestId as Any)])
        case .rateLimit(let message, let retryAfterSeconds, let hint, let requestId):
            ("rateLimit", [
                ("message", message), ("retryAfterSeconds", retryAfterSeconds as Any), ("hint", hint as Any),
                ("requestId", requestId as Any),
            ])
        case .network(let message, let cause):
            ("network", [("message", message), ("cause", cause as Any)])
        case .api(let message, let httpStatus, let hint, let requestId):
            ("api", [("message", message), ("httpStatus", httpStatus as Any), ("hint", hint as Any), ("requestId", requestId as Any)])
        case .validation(let message, let httpStatus, let hint, let requestId, let body):
            ("validation", [
                ("message", message), ("httpStatus", httpStatus), ("hint", hint as Any), ("requestId", requestId as Any),
                ("body", body.map { WithheldBody(byteCount: $0.utf8.count) } as Any),
            ])
        case .ambiguous(let resource, let matches, let hint):
            ("ambiguous", [("resource", resource), ("matches", matches), ("hint", hint as Any)])
        case .usage(let message, let hint):
            ("usage", [("message", message), ("hint", hint as Any)])
        case .cacheMiss(let message, let httpStatus):
            ("cacheMiss", [("message", message), ("httpStatus", httpStatus as Any)])
        }
    }

    /// A 422 body as it renders: its size.
    private struct WithheldBody: CustomStringConvertible, CustomDebugStringConvertible {
        let byteCount: Int
        var description: String { "<\(byteCount) bytes withheld>" }
        var debugDescription: String { description }
    }

    // MARK: - Factory Methods

    /// Creates an appropriate error from an HTTP response.
    package static func fromHTTPResponse(
        status: Int,
        data: Data?,
        headers: [String: String],
        requestId: String?,
        onlyIfCached: Bool = false
    ) -> FizzyError {
        // RFC 9111 §5.2.1.7: a 504 is the answer to only-if-cached when nothing
        // is stored. The request asked not to reach the origin, so a resend
        // cannot change the answer.
        if status == 504, onlyIfCached {
            return .cacheMiss(message: cacheMissMessage(httpStatus: 504), httpStatus: 504)
        }
        let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let message = truncate(
            (body?["error"] as? String) ?? HTTPURLResponse.localizedString(forStatusCode: status)
        )
        let hint = truncate(body?["error_description"] as? String)
        // The server's Retry-After rides a 429's or 503's error, for a caller
        // to wait out what the client did not (one past the ceiling, or one
        // on the last attempt).
        let retryAfter = status == 429 || status == 503 ? parseRetryAfter(headers["Retry-After"]) : nil
        let retryHint = retryAfter.map { "Retry after \($0) seconds" } ?? hint

        switch status {
        case 401:
            return .auth(message: message, hint: hint, requestId: requestId)
        case 403:
            return .forbidden(message: message, hint: hint, requestId: requestId)
        case 404:
            return .notFound(message: message, hint: hint, requestId: requestId)
        case 429:
            return .rateLimit(
                message: message, retryAfterSeconds: retryAfter,
                hint: retryHint, requestId: requestId
            )
        case 400:
            return .validation(
                message: message, httpStatus: status,
                hint: hint, requestId: requestId
            )
        case 422:
            return .validation(
                message: truncate(validationMessage(body)), httpStatus: status,
                hint: hint, requestId: requestId,
                body: data.flatMap { $0.isEmpty ? nil : String(data: $0, encoding: .utf8) }
            )
        default:
            return .api(
                message: message, httpStatus: status,
                hint: retryHint, requestId: requestId
            )
        }
    }

    /// The message a cache miss carries.
    static func cacheMissMessage(httpStatus: Int?) -> String {
        httpStatus.map { "Cache-only read found nothing stored (HTTP \($0) to only-if-cached)" }
            ?? "Cache-only read found nothing stored"
    }

    /// Whether a request's headers carry `Cache-Control: only-if-cached`:
    /// the name compared case-insensitively, directives comma-separated.
    static func carriesOnlyIfCached(_ headers: [String: String]) -> Bool {
        headers.contains { name, value in
            name.caseInsensitiveCompare("Cache-Control") == .orderedSame && directivesIncludeOnlyIfCached(value)
        }
    }

    /// Whether a `Cache-Control` value includes the `only-if-cached` directive.
    static func directivesIncludeOnlyIfCached(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == "only-if-cached"
        }
    }

    /// The message for a 422. Fizzy answers one with `{"error": "..."}`, or
    /// with Rails' per-field errors, `{"avatar": ["must be a JPEG, PNG, GIF,
    /// or WebP image"]}` (Fizzy's docs/api/README.md, "Error Responses"). The
    /// message is the server's own non-empty `error` string, then its
    /// `message` string; failing those, the field errors, each
    /// `field: message, message`, joined with `; ` in sorted key order
    /// (UTF-8 byte order, as every SDK sorts, so the message does not depend
    /// on the order `JSONSerialization` hands keys back in); failing that,
    /// "Validation failed". A field's value counts when it is a non-empty
    /// string or a list of strings (empty strings and nulls dropped); any
    /// other value is skipped. A list-valued `message` or `error` is a field
    /// like any other.
    static func validationMessage(_ body: [String: Any]?) -> String {
        guard let body else { return "Validation failed" }
        if let error = body["error"] as? String, !error.isEmpty { return error }
        if let message = body["message"] as? String, !message.isEmpty { return message }
        let parts = body.keys
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            .compactMap { field -> String? in
                let messages = fieldMessages(body[field])
                return messages.isEmpty ? nil : "\(field): \(messages.joined(separator: ", "))"
            }
        return parts.isEmpty ? "Validation failed" : parts.joined(separator: "; ")
    }

    /// A field's messages: one non-empty string, or a list of strings and nulls.
    private static func fieldMessages(_ value: Any?) -> [String] {
        if let string = value as? String {
            return string.isEmpty ? [] : [string]
        }
        guard let list = value as? [Any],
              list.allSatisfy({ $0 is String || $0 is NSNull }) else { return [] }
        return list.compactMap { ($0 as? String).flatMap { $0.isEmpty ? nil : $0 } }
    }

    // MARK: - Private Helpers

    private static let maxMessageLength = 500

    private static func truncate(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        if s.count <= maxMessageLength { return s }
        return String(s.prefix(maxMessageLength - 3)) + "..."
    }

    private static func truncate(_ s: String) -> String {
        if s.count <= maxMessageLength { return s }
        return String(s.prefix(maxMessageLength - 3)) + "..."
    }

    /// The longest Retry-After the client waits out before resending. A
    /// Retry-After past it is not waited out: the answer goes back to the
    /// caller as the error it is, carrying the server's Retry-After.
    public static let maxRetryAfterWaitSeconds = 60

    /// The largest Retry-After the parser reports: a wider value, delta or
    /// HTTP-date, saturates here rather than overflowing.
    package static let maxRetryAfterSeconds = 2_147_483_647

    /// Parses a Retry-After header value (seconds or HTTP-date), saturated at
    /// ``maxRetryAfterSeconds``. Zero, a past date, a sign or anything else is
    /// no value.
    package static func parseRetryAfter(_ value: String?) -> Int? {
        guard let value, !value.isEmpty else { return nil }
        if let seconds = retryAfterDelta(value) {
            return seconds > 0 ? seconds : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: value) {
            let seconds = date.timeIntervalSinceNow.rounded(.up)
            guard seconds > 0 else { return nil }
            return seconds >= Double(maxRetryAfterSeconds) ? maxRetryAfterSeconds : Int(seconds)
        }
        return nil
    }

    /// A Retry-After delta-seconds (`1*DIGIT`, zero included), saturated at
    /// ``maxRetryAfterSeconds``; nil for anything but digits. The running
    /// value is capped at each digit, so no value is too wide to read.
    package static func retryAfterDelta(_ value: String) -> Int? {
        var seconds = 0
        for byte in value.utf8 {
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
            seconds = min(seconds * 10 + Int(byte - UInt8(ascii: "0")), maxRetryAfterSeconds)
        }
        return value.isEmpty ? nil : seconds
    }
}

/// Every rendering of an error (`print`, interpolation, `String(reflecting:)`,
/// `dump`) spells it as Swift would, `validation(message: …, body: …)`, with
/// a 422's body as its size (see `rendering`).
extension FizzyError: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        let (name, members) = rendering
        return "\(name)(\(members.map { "\($0.label): \(String(reflecting: $0.value))" }.joined(separator: ", ")))"
    }

    public var debugDescription: String { "\(String(reflecting: FizzyError.self)).\(description)" }

    public var customMirror: Mirror {
        let (name, members) = rendering
        return Mirror(self, children: [(label: name as String?, value: Mirror(self, children: members.map { (label: $0.label as String?, value: $0.value) }) as Any)], displayStyle: .enum)
    }
}
