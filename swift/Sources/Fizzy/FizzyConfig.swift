import Foundation

/// Configuration for a Fizzy SDK client.
///
/// Provides sensible defaults matching the other SDK implementations.
/// All properties are immutable after construction.
public struct FizzyConfig: Sendable {
    /// Base URL for the Fizzy API.
    public let baseURL: String

    /// User-Agent header value sent with every request.
    public let userAgent: String

    /// Whether to automatically retry on 429/503 responses.
    public let enableRetry: Bool

    /// Whether to enable ETag-based HTTP caching.
    public let enableCache: Bool

    /// Maximum number of pages to follow during pagination (safety cap).
    public let maxPages: Int

    /// Request timeout interval in seconds: each attempt of an API request
    /// as a whole, from send to the last byte of its answer, as well as
    /// URLSession's idle timer. Not an upload's storage PUT, which has bounds
    /// of its own.
    public let timeoutInterval: TimeInterval

    /// Allow HTTP (non-TLS) connections. Required for self-hosted instances
    /// accessed over private networks (e.g., Tailscale). Default: `false`.
    ///
    /// Waives the HTTPS requirement for every host. Prefer
    /// `developmentHTTPHosts`, which waives it for the hosts it names alone.
    public let allowInsecure: Bool

    /// Hosts that may use plain HTTP the way localhost may, lowercased.
    ///
    /// For a development or self-hosted Fizzy reached over a LAN name such as
    /// `fizzy.10.0.1.1.nip.io`, which no localhost form covers. Each entry is
    /// a bare host, matched exactly and case-insensitively against the host
    /// `URL(string:)` parses from a URL (userinfo and port aside), on any
    /// port: no wildcard and no suffix rule, so listing `fizzy.test` does not
    /// admit `storage.fizzy.test`. It exempts those hosts from HTTPS only,
    /// never from the same-origin checks: a request, pagination Link or
    /// redirect to a different listed host is refused as any other foreign
    /// origin is, and credentials go only to the base URL's origin. The
    /// analogue of App Transport Security's `NSExceptionDomains`.
    ///
    /// The narrow form of `allowInsecure`, which waives HTTPS for every host;
    /// with `allowInsecure` on, this list changes nothing. Set it only in
    /// debug builds, and only in code: the SDK reads it from nowhere else.
    public let developmentHTTPHosts: Set<String>

    /// SDK version string.
    public static let sdkVersion = "0.5.1"

    /// Fizzy API version this SDK targets.
    public static let apiVersion = "2026-03-01"

    /// Default User-Agent header value.
    public static let defaultUserAgent = "fizzy-sdk-swift/\(sdkVersion) (api:\(apiVersion))"

    /// Default base URL for the Fizzy API.
    public static let defaultBaseURL = "https://app.fizzy.do"

    /// Creates a new configuration with the given options.
    ///
    /// - Parameters:
    ///   - baseURL: API base URL (default: `https://app.fizzy.do`)
    ///   - userAgent: User-Agent header (default: `fizzy-sdk-swift/VERSION (api:API_VERSION)`)
    ///   - enableRetry: Enable automatic retry on 429/503 (default: `true`)
    ///   - enableCache: Enable ETag-based caching (default: `false`)
    ///   - maxPages: Maximum pages to follow (default: `10_000`)
    ///   - timeoutInterval: Request timeout in seconds, each attempt as a whole (default: `30`)
    ///   - allowInsecure: Allow HTTP connections for self-hosted instances (default: `false`)
    ///   - developmentHTTPHosts: Bare hosts that may use plain HTTP, for a
    ///     development or self-hosted server (default: none). An entry that is
    ///     empty or carries a scheme, port, path, userinfo or `*` traps.
    public init(
        baseURL: String = defaultBaseURL,
        userAgent: String = defaultUserAgent,
        enableRetry: Bool = true,
        enableCache: Bool = false,
        maxPages: Int = 10_000,
        timeoutInterval: TimeInterval = 30,
        allowInsecure: Bool = false,
        developmentHTTPHosts: Set<String> = []
    ) {
        // A malformed entry would silently match nothing, leaving the caller
        // debugging a refused base URL rather than the entry they mistyped. A
        // trap, as for an HTTP base URL: this initializer cannot throw.
        for entry in developmentHTTPHosts {
            if let refusal = Self.developmentHostRefusal(entry) {
                preconditionFailure(
                    "developmentHTTPHosts entry \"\(entry)\" \(refusal); give a bare host such as \"fizzy.10.0.1.1.nip.io\"")
            }
        }
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.userAgent = userAgent
        self.enableRetry = enableRetry
        self.enableCache = enableCache
        self.maxPages = maxPages
        self.timeoutInterval = timeoutInterval
        self.allowInsecure = allowInsecure
        self.developmentHTTPHosts = Set(developmentHTTPHosts.map { $0.lowercased() })
    }

    /// Why `entry` is not a bare host, or nil when it is. The final check
    /// parses it with `URL(string:)`, the parser the transport dials with,
    /// so an entry is accepted only when that parser reads it back as exactly
    /// this host.
    static func developmentHostRefusal(_ entry: String) -> String? {
        if entry.isEmpty { return "is empty" }
        if entry.contains("*") { return "is a wildcard; entries match one host exactly" }
        if entry.contains("://") { return "carries a scheme" }
        if entry.contains("@") { return "carries userinfo" }
        if entry.contains(where: { "/?#\\".contains($0) }) { return "carries a path" }
        if entry.contains(where: { ":[]".contains($0) }) { return "carries a port; any port is allowed for a listed host" }
        if entry.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value >= 0x7F }) {
            return "has a space, control or non-ASCII character"
        }
        guard URL(string: "http://\(entry)/")?.host?.lowercased() == entry.lowercased() else {
            return "is not a bare host"
        }
        return nil
    }

    /// This configuration with `userAgent` in place of its own.
    package func withUserAgent(_ userAgent: String) -> FizzyConfig {
        FizzyConfig(
            baseURL: baseURL, userAgent: userAgent, enableRetry: enableRetry, enableCache: enableCache,
            maxPages: maxPages, timeoutInterval: timeoutInterval, allowInsecure: allowInsecure,
            developmentHTTPHosts: developmentHTTPHosts)
    }
}
