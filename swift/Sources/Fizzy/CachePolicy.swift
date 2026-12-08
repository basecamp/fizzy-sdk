import Foundation

/// How one call uses the response cache (basecamp-sdk SPEC §13 "Cache Policy
/// and Reactive Reads").
///
/// Set it under ``CachePolicy/Key``, the one ``RequestOptions`` value key the
/// SDK reads:
///
/// ```swift
/// let board = try await client.boards.get(
///     accountId: "999", boardId: "1",
///     requestOptions: .init().with(CachePolicy.Key.self, .cacheOnly))
/// ```
///
/// Each value means what the matching HTTP request directive means (RFC 9111
/// §5.2.1), one request wide, and affects only GETs: on any other method the
/// policy has no effect, and an app executor's `ExecutorRequest/requestOptions`
/// carry `.default` in its place.
///
/// With the SDK's ETag cache on (`FizzyConfig/enableCache`), that cache is
/// the store: `.cacheOnly` is answered from it without sending anything, and
/// `.networkOnly` goes to the origin, revalidating what it holds. The store
/// steps aside for a call carrying `configure` or any caller header; such a
/// call under `.cacheOnly` is a cache miss, nothing sent.
///
/// With no store (the cache off, or an app executor), the SDK sends the
/// directive as `Cache-Control` (before the caller's headers, so a caller
/// `Cache-Control` replaces it), and the transport or executor receives the
/// key with the rest of the options, so an HTTP cache underneath can honour it.
public enum CachePolicy: Sendable, Equatable {
    /// Revalidate: send the stored validator; a 304 is answered from the store.
    case `default`
    /// Answer from the store without sending anything; nothing stored throws
    /// `FizzyError.cacheMiss`. HTTP's `only-if-cached`.
    case cacheOnly
    /// Go to the origin before using anything stored (RFC 9111 §5.2.1.4):
    /// the validator may be sent and a 304 confirms what is stored; store what
    /// comes back. HTTP's `no-cache`.
    case networkOnly

    /// The request-options key the SDK reads the policy from.
    public enum Key: RequestOptionKey {
        public typealias Value = CachePolicy
    }

    /// The `Cache-Control` request directive this policy means, if any.
    var directive: String? {
        switch self {
        case .default: nil
        case .cacheOnly: "only-if-cached"
        case .networkOnly: "no-cache"
        }
    }
}
