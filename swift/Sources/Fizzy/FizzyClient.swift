import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The main entry point for the Fizzy SDK.
///
/// Creates an HTTP client configured with authentication, retry,
/// caching, and hooks. Provides direct access to API services.
///
/// ```swift
/// let client = FizzyClient(
///     accessToken: "your-token",
///     userAgent: "my-app/1.0 (you@example.com)"
/// )
///
/// let identity = try await client.identity.me()
/// let boards = try await client.boards.list(accountId: "abc123")
/// ```
public final class FizzyClient: Sendable {
    /// The client configuration.
    public let config: FizzyConfig

    /// The hooks for observability.
    public let hooks: any FizzyHooks

    /// The internal HTTP client used by all services.
    package let httpClient: HTTPClient

    /// The client's read-your-writes tokens (README "Read-your-writes
    /// tokens"): what its writes earned, sent back on its reads. The SDK
    /// fills and reads it on its own; the handle is for traffic the SDK does
    /// not send.
    public var freshAfter: FreshAfterJar { httpClient.freshAfter }

    /// Creates a client with a static access token.
    ///
    /// - Parameters:
    ///   - accessToken: Bearer access token string.
    ///   - userAgent: Required User-Agent identifying your app (e.g., "MyApp/1.0 (you@example.com)").
    ///   - config: Configuration options (defaults are sensible for most uses).
    ///   - hooks: Optional observability hooks.
    public convenience init(
        accessToken: String,
        userAgent: String,
        config: FizzyConfig = FizzyConfig(),
        hooks: (any FizzyHooks)? = nil
    ) {
        self.init(
            tokenProvider: StaticTokenProvider(accessToken),
            userAgent: userAgent,
            config: config,
            hooks: hooks
        )
    }

    /// Creates a client with a custom token provider.
    ///
    /// Use this initializer for token refresh scenarios.
    ///
    /// - Parameters:
    ///   - tokenProvider: A provider that returns access tokens.
    ///   - userAgent: Required User-Agent identifying your app.
    ///   - config: Configuration options.
    ///   - hooks: Optional observability hooks.
    ///   - transport: Optional custom transport (for testing).
    public convenience init(
        tokenProvider: any TokenProvider,
        userAgent: String,
        config: FizzyConfig = FizzyConfig(),
        hooks: (any FizzyHooks)? = nil,
        transport: (any Transport)? = nil
    ) {
        self.init(
            auth: BearerAuth(tokenProvider: tokenProvider),
            userAgent: userAgent,
            config: config,
            hooks: hooks,
            transport: transport
        )
    }

    /// Creates a client with a custom authentication strategy.
    ///
    /// Use this initializer for non-Bearer authentication schemes
    /// such as cookie-based auth or custom API keys.
    ///
    /// - Parameters:
    ///   - auth: An authentication strategy applied to every request.
    ///   - userAgent: Required User-Agent identifying your app.
    ///   - config: Configuration options.
    ///   - hooks: Optional observability hooks.
    ///   - transport: Optional custom transport (for testing).
    public init(
        auth: any AuthStrategy,
        userAgent: String,
        config: FizzyConfig = FizzyConfig(),
        hooks: (any FizzyHooks)? = nil,
        transport: (any Transport)? = nil
    ) {
        let effectiveConfig = config.withUserAgent(userAgent)
        let effectiveHooks = hooks ?? NoopHooks()
        let effectiveTransport = transport ?? URLSessionTransport()
        let cache = config.enableCache ? ETagCache() : nil

        // Validate base URL uses HTTPS (skip for localhost/loopback, a listed
        // development host, or explicit opt-out)
        if let url = URL(string: effectiveConfig.baseURL) {
            do {
                try HTTPClient.requireSecureTransport(
                    url, allowInsecure: effectiveConfig.allowInsecure,
                    developmentHosts: effectiveConfig.developmentHTTPHosts)
            } catch {
                preconditionFailure("Base URL must use HTTPS: \(effectiveConfig.baseURL)")
            }
        }

        self.config = effectiveConfig
        self.hooks = effectiveHooks
        self.httpClient = HTTPClient(
            transport: effectiveTransport,
            authStrategy: auth,
            config: effectiveConfig,
            hooks: effectiveHooks,
            cache: cache
        )
    }

    /// Creates a client that sends every API request through `executor`.
    ///
    /// The SDK steps aside: no auth, no retry, no ETag cache, no redirect
    /// policy. Each request (each page of a walk) is exactly one
    /// `RequestExecutor/execute(_:)`, and request hooks fire once around it.
    /// `RequestOptions.configure` is refused (there is no `URLRequest` to
    /// configure); headers and values reach the executor on the
    /// `ExecutorRequest`. Errors the executor throws reach the caller
    /// unchanged, except `ExecutorError.cacheMiss` (`FizzyError.cacheMiss`),
    /// `ExecutorError.timedOut` (a retryable `FizzyError.network`) and
    /// cancellation (`CancellationError`). To keep the SDK's stack, wrap a
    /// `DefaultExecutor`.
    ///
    /// - Parameters:
    ///   - executor: Sends each request and returns the final response.
    ///   - userAgent: Required User-Agent identifying your app.
    ///   - config: Configuration options. `enableCache` must be off: the ETag
    ///     cache belongs to the default executor.
    ///   - hooks: Optional observability hooks.
    ///   - storageTransport: The transport an upload's storage hop rides (the
    ///     PUT of a file's bytes to its `direct_upload.url`), as given; never
    ///     the executor, since that PUT is not an API request and carries no
    ///     credential. Nil: the SDK's own bare session
    ///     (`Transport/storageTransport`).
    /// - Throws: `FizzyError.usage` when `config.enableCache` is on, or the
    ///   base URL is not HTTPS (localhost and `developmentHTTPHosts` aside, or
    ///   `allowInsecure`).
    public init(
        executor: any RequestExecutor,
        userAgent: String,
        config: FizzyConfig = FizzyConfig(),
        hooks: (any FizzyHooks)? = nil,
        storageTransport: (any Transport)? = nil
    ) throws {
        if config.enableCache {
            throw FizzyError.usage(
                message: "enableCache cannot be combined with a RequestExecutor: the ETag cache belongs to the default executor",
                hint: "Cache in your executor, or wrap a DefaultExecutor built with enableCache")
        }
        let effectiveConfig = config.withUserAgent(userAgent)
        if let url = URL(string: effectiveConfig.baseURL) {
            try HTTPClient.requireSecureTransport(
                url, allowInsecure: effectiveConfig.allowInsecure,
                developmentHosts: effectiveConfig.developmentHTTPHosts)
        }
        let effectiveHooks = hooks ?? NoopHooks()
        self.config = effectiveConfig
        self.hooks = effectiveHooks
        self.httpClient = HTTPClient(
            transport: ExecutorOwnsTransport(),
            authStrategy: ExecutorOwnsAuth(),
            config: effectiveConfig,
            hooks: effectiveHooks,
            cache: nil,
            appExecutor: executor,
            storageTransport: storageTransport
        )
    }

    /// The account-level client that hosts `FizzyClient`'s service accessors
    /// (`client.boards` is `serviceHost.boards`), so both spellings share one
    /// cached service. Each service target's generated accessors use it.
    package var serviceHost: AccountClient {
        service("__account") { AccountClient(client: self) }
    }

    // MARK: - Service Cache

    private let lock = NSLock()
    // Nonisolated(unsafe) because access is serialized by NSLock
    nonisolated(unsafe) private var serviceCache: [String: Any] = [:]

    /// Returns a cached service instance, creating it with the factory if needed.
    ///
    /// This method is the extension point for adding services from external packages.
    /// Services are created lazily on first access and cached for the lifetime of
    /// this `FizzyClient`.
    ///
    /// - Parameters:
    ///   - key: Unique string key for the service (typically the property name).
    ///   - factory: Closure that creates the service instance.
    /// - Returns: The cached or newly created service instance.
    public func service<T>(_ key: String, factory: () -> T) -> T {
        lock.withLock {
            if let existing = serviceCache[key] as? T {
                return existing
            }
            let instance = factory()
            serviceCache[key] = instance
            return instance
        }
    }
}

// MARK: - Conformance seam

extension FizzyClient {
    /// Shortens this client's storage stall bound (README "Uploads": two
    /// minutes, the time an upload's PUT may go with no bytes moving before
    /// it fails as a retryable network error) to `seconds`, so the
    /// conformance runner's `storageStallTimeoutMs` cases can hold a PUT open
    /// past it without waiting minutes. SPI (`@_spi(FizzyConformance)`), not
    /// API: the bound is a constant, not configuration, and only a module
    /// that imports the SPI by name sees this. A non-positive value changes
    /// nothing.
    @_spi(FizzyConformance)
    public func setStorageStallTimeoutForConformance(_ seconds: TimeInterval) {
        httpClient.overrideStorageStall(seconds)
    }
}
