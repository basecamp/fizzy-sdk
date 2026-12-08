import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A caller-defined key for a value carried in ``RequestOptions``.
///
/// Declare one type per value your transport understands; its `Value` is the
/// type that value has. The SDK never reads, copies, logs or serializes a value
/// — it only hands the whole ``RequestOptions`` to
/// ``Transport/data(for:requestOptions:)``.
///
/// ```swift
/// enum CachePolicyKey: RequestOptionKey {
///     typealias Value = MyCachePolicy
/// }
/// ```
public protocol RequestOptionKey {
    /// The type of the value stored under this key.
    associatedtype Value: Sendable
}

/// Per-call options carried, unread, to the caller's ``Transport`` on every
/// request a call makes: each retry attempt and every page a walk fetches.
///
/// Every generated operation takes a trailing
/// `requestOptions: RequestOptions = .init()`. The empty default changes
/// nothing: same requests, same headers.
///
/// - Values (set with ``with(_:_:)``, read with the subscript): opaque,
///   keyed by ``RequestOptionKey`` types the caller defines. Never read by the
///   SDK and never put on the wire by it.
/// - ``headers``: extra request headers sent on every request the call makes.
///   `Authorization`, `Cookie`, `User-Agent`, `Accept` and `Content-Type`
///   are the SDK's (compared case-insensitively; `Cookie` because
///   ``CookieAuth`` carries the session in it); naming one, a transport
///   header (`Host`, `Content-Length`, `Transfer-Encoding`, `Connection`,
///   `Keep-Alive`, `Upgrade`, `Expect`, `TE`, `Trailer`), a name that is
///   not an RFC 9110 token, two names differing only by case, or a value
///   containing CR, LF or NUL is a `usage` error thrown before any request is
///   sent.
/// - ``configure``: runs on the `URLRequest` just before each send, after the
///   SDK's own headers and the caller's ``headers``; it may change anything
///   but the request's origin (scheme, host, port) and method. Changing either
///   is a `usage` error and nothing is sent.
///
/// Caller headers and `configure` apply only to API-origin requests.
/// ``URLSessionTransport`` never follows a redirect off the API origin, so
/// neither travels to another origin. A redirect it follows on the origin is
/// sent like the first request: from the SDK's request, with the caller's
/// headers and then `configure`, which sees the hop's own URL.
public struct RequestOptions: Sendable {
    private var values: [ObjectIdentifier: any Sendable]

    /// The request this attempt or page started from, for rebuilding a
    /// redirect hop. Set by the SDK; not a value the caller reads.
    var redirectBase: RedirectBase?

    /// Set by the SDK when its ETag cache put an `If-None-Match` on the
    /// request: that validator names the requested URL's entry, so
    /// `URLSessionTransport` drops it from every redirect hop. Never set when
    /// the caller's headers or `configure` are in play (the cache steps aside
    /// for those), so a caller's own validator still goes.
    var dropsSDKValidatorOnRedirect = false

    /// Extra headers sent on every request the call makes. A same-named header
    /// the SDK set but does not own (such as an ETag-cache `If-None-Match`) is
    /// replaced; an owned header is refused with a `usage` error.
    public var headers: [String: String]

    /// Mutates the native request just before each send — every retry attempt
    /// and every page — after the SDK's last word on it. It may change anything
    /// but the origin and the method; changing either is a `usage` error.
    public var configure: (@Sendable (inout URLRequest) -> Void)?

    /// Creates request options. The no-argument form is the empty default.
    public init(
        headers: [String: String] = [:],
        configure: (@Sendable (inout URLRequest) -> Void)? = nil
    ) {
        self.values = [:]
        self.redirectBase = nil
        self.dropsSDKValidatorOnRedirect = false
        self.headers = headers
        self.configure = configure
    }

    /// Returns a copy carrying `value` under `key`.
    public func with<K: RequestOptionKey>(_ key: K.Type, _ value: K.Value) -> RequestOptions {
        var copy = self
        copy[key] = value
        return copy
    }

    /// The value stored under `key`, or nil.
    public subscript<K: RequestOptionKey>(_ key: K.Type) -> K.Value? {
        get { values[ObjectIdentifier(key)] as? K.Value }
        set { values[ObjectIdentifier(key)] = newValue }
    }

    /// The value stored under `key`, or nil. Same as the subscript.
    public func value<K: RequestOptionKey>(for key: K.Type) -> K.Value? {
        self[key]
    }

    /// True when there are no values, no headers and no `configure` hook.
    public var isEmpty: Bool {
        values.isEmpty && headers.isEmpty && configure == nil
    }

    // MARK: - SDK internals

    /// Headers the SDK sets itself; a caller header naming one is refused.
    /// `Cookie` is Fizzy's addition: ``CookieAuth`` sends the session as
    /// `Cookie: session_token=…`, so it is refused under either strategy.
    static let ownedHeaders: Set<String> = ["authorization", "cookie", "user-agent", "accept", "content-type"]

    /// Framing and routing are the transport's. One list in every SDK,
    /// whatever URLSession would let through: it drops some of these silently
    /// and sends others, letting a caller reframe or reroute the request.
    static let transportHeaders: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection", "keep-alive", "upgrade", "expect", "te", "trailer",
    ]

    /// Refuses headers the SDK owns or the HTTP stack cannot send safely.
    /// Run once per call, before any request is sent.
    func validate() throws {
        var seen: Set<String> = []
        for (name, value) in headers {
            guard Self.isToken(name) else {
                throw FizzyError.usage(
                    message: "Request option header name is not a valid HTTP token: \(name.prefix(64))",
                    hint: nil)
            }
            if Self.ownedHeaders.contains(name.lowercased()) {
                throw FizzyError.usage(
                    message: "Request option header \(name) is set by the SDK and cannot be overridden",
                    hint: "Use RequestOptions.configure to change the request directly")
            }
            if Self.transportHeaders.contains(name.lowercased()) {
                throw FizzyError.usage(
                    message: "Request option header \(name) is managed by the HTTP transport (framing or routing) and cannot be set per call",
                    hint: nil)
            }
            // A dictionary keeps "X-Trace" and "x-trace" apart, but HTTP does
            // not: which value won would depend on iteration order.
            guard seen.insert(name.lowercased()).inserted else {
                throw FizzyError.usage(
                    message: "Request option header \(name) is given more than once, differing only by case",
                    hint: nil)
            }
            if value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) {
                throw FizzyError.usage(
                    message: "Request option header \(name) has a value containing CR, LF or NUL",
                    hint: nil)
            }
        }
    }

    /// True when the caller sent its own validator (`If-None-Match` or
    /// `If-Modified-Since`), so the request is the caller's conditional GET.
    var hasConditionalHeader: Bool {
        headers.keys.contains {
            $0.caseInsensitiveCompare("If-None-Match") == .orderedSame
                || $0.caseInsensitiveCompare("If-Modified-Since") == .orderedSame
        }
    }

    /// Whether the SDK's ETag cache takes part in a call made with these
    /// options: only a plain one. A caller header can change what the response
    /// is (a conditional GET's 304 is that response, not a cached success),
    /// and `configure` can change anything, so the cache adds no validator,
    /// answers no 304 and stores nothing for either.
    var allowsETagCache: Bool {
        headers.isEmpty && configure == nil
    }

    /// Sets the caller's headers over the SDK's, replacing a same-named
    /// header the SDK set but does not own. Validated headers only.
    func applyHeaders(to request: inout URLRequest) {
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    /// The SDK's request for one attempt or page, before the caller's headers
    /// and `configure`, the request as the SDK handed it to the transport, and
    /// the caller-header set the attempt applied: the options' headers, or an
    /// `ExecutorRequest`'s whole set as a wrapping executor left it.
    struct RedirectBase: Sendable {
        let sdkRequest: URLRequest
        let sent: URLRequest
        let callerHeaders: [String: String]
    }

    /// These options carrying the request an attempt started from, so
    /// ``URLSessionTransport`` can rebuild a redirect hop from it. Unchanged
    /// when there are no headers and no `configure`: a hop is then sent as
    /// URLSession built it.
    /// `callerHeaders` is the set the attempt applied over the SDK's
    /// request (an `ExecutorRequest`'s headers on the default executor), so a
    /// hop gets what the attempt got, not only the names these options carry.
    func redirecting(
        from sdkRequest: URLRequest, sent: URLRequest, callerHeaders: [String: String]? = nil
    ) -> RequestOptions {
        guard !headers.isEmpty || configure != nil else { return self }
        var copy = self
        copy.redirectBase = RedirectBase(sdkRequest: sdkRequest, sent: sent, callerHeaders: callerHeaders ?? headers)
        return copy
    }

    /// A same-origin redirect hop, sent as the first request was: URLSession's
    /// next request with every header the caller's headers or `configure` set,
    /// changed or removed on the previous request put back as the SDK had it,
    /// then the caller's headers, then `configure` with its origin and method
    /// checks. So `configure` never sees its own previous edit, and a header it
    /// derives from the URL is the hop's. A header the transport added before
    /// URLSession sent the first request stays. Returns the hop and the base the
    /// next hop starts from (nil for empty options, whose hops are sent as
    /// URLSession built them). Throws `usage` as ``configured(_:)`` does.
    func redirectHop(_ next: URLRequest, from base: RedirectBase?) throws -> (request: URLRequest, base: RedirectBase?) {
        guard !headers.isEmpty || configure != nil else { return (next, nil) }
        var hop = next
        if let base {
            for (name, value) in base.sent.allHTTPHeaderFields ?? [:]
            where base.sdkRequest.value(forHTTPHeaderField: name) != value {
                hop.setValue(base.sdkRequest.value(forHTTPHeaderField: name), forHTTPHeaderField: name)
            }
            for (name, value) in base.sdkRequest.allHTTPHeaderFields ?? [:]
            where base.sent.value(forHTTPHeaderField: name) == nil {
                hop.setValue(value, forHTTPHeaderField: name)
            }
        }
        let rebuilt = hop
        let callerHeaders = base?.callerHeaders ?? headers
        for (name, value) in callerHeaders {
            hop.setValue(value, forHTTPHeaderField: name)
        }
        let sent = try configured(hop)
        return (sent, RedirectBase(sdkRequest: rebuilt, sent: sent, callerHeaders: callerHeaders))
    }

    /// `configure`, with its origin and method checks, over a request that
    /// already carries the SDK's and the caller's headers.
    ///
    /// Throws `usage` when `configure` moved the request to another origin
    /// (or left it without one), or changed its method: caller code may change
    /// anything on the request but where it goes, so the credentials the SDK
    /// attached never leave the API origin, and retry eligibility and the
    /// cache were decided for the method the SDK built. Called before each
    /// send, so nothing is sent.
    func configured(_ request: URLRequest) throws -> URLRequest {
        guard let configure else { return request }
        var applied = request
        configure(&applied)
        guard let before = request.url?.absoluteString,
              let after = applied.url?.absoluteString,
              isSameOrigin(before, after) else {
            throw FizzyError.usage(
                message: "RequestOptions.configure changed the request's origin (scheme, host or port)",
                hint: "configure may change anything on the request but where it is sent")
        }
        guard (applied.httpMethod ?? "GET").uppercased() == (request.httpMethod ?? "GET").uppercased() else {
            throw FizzyError.usage(
                message: "RequestOptions.configure may not change the request's method",
                hint: "configure may change anything on the request but its method and where it is sent")
        }
        return applied
    }

    /// RFC 9110 §5.6.2 `token`: one or more tchar.
    private static func isToken(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9":
                return true
            case "!", "#", "$", "%", "&", "'", "*", "+", "-", ".", "^", "_", "`", "|", "~":
                return true
            default:
                return false
            }
        }
    }
}
