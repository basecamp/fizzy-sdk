/// A type that provides access tokens for API authentication.
///
/// Implement this protocol to supply tokens to the SDK.
/// Tokens are requested before each API call, allowing for
/// automatic token refresh.
public protocol TokenProvider: Sendable {
    /// Returns the current access token.
    ///
    /// Called before each API request. Implementations may cache
    /// the token and refresh it when expired.
    func accessToken() async throws -> String
}

/// A token provider that returns a static token string.
///
/// Suitable for scripts, testing, and scenarios where tokens
/// don't need to be refreshed.
///
/// ```swift
/// let client = FizzyClient(
///     accessToken: "your-token",
///     userAgent: "my-app/1.0 (you@example.com)"
/// )
/// ```
public struct StaticTokenProvider: TokenProvider, Sendable {
    /// [REDACTED] wherever the provider is rendered; ``accessToken()`` answers it.
    private let token: Redacted<String>

    /// Creates a static token provider with the given token.
    public init(_ token: String) {
        self.token = Redacted(value: token)
    }

    public func accessToken() async throws -> String {
        token.value
    }
}
