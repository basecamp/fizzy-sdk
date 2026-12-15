import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Controls how authentication is applied to HTTP requests.
///
/// The default strategy is ``BearerAuth``, which uses a ``TokenProvider``
/// to set the Authorization header with a Bearer token.
///
/// Fizzy also supports ``CookieAuth`` for session-based authentication.
///
/// ```swift
/// struct CustomAuth: AuthStrategy {
///     let apiKey: String
///     func authenticate(_ request: inout URLRequest) async throws {
///         request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
///     }
/// }
/// ```
/// Refuses a credential with CR, LF or NUL, which no header can carry, as
/// `auth` with a fixed message that never names it (basecamp-sdk #1182).
func refuseUnsendableCredential(_ values: some Sequence<String>) throws {
    if values.contains(where: { $0.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" } }) {
        throw FizzyError.auth(message: "Auth strategy set a header that is not a valid header value", hint: nil, requestId: nil)
    }
}

public protocol AuthStrategy: Sendable {
    /// Apply authentication to the given URL request.
    func authenticate(_ request: inout URLRequest) async throws
}

/// Bearer token authentication strategy (default).
///
/// Sets the Authorization header with "Bearer {token}" from a ``TokenProvider``.
public struct BearerAuth: AuthStrategy {
    /// [REDACTED] wherever the strategy is rendered, whatever provider it is.
    private let tokenProvider: Redacted<any TokenProvider>

    /// Creates a BearerAuth strategy from a token provider.
    public init(tokenProvider: any TokenProvider) {
        self.tokenProvider = Redacted(value: tokenProvider)
    }

    public func authenticate(_ request: inout URLRequest) async throws {
        let token = try await tokenProvider.value.accessToken()
        try refuseUnsendableCredential([token])
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
}
