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
/// §5.2.1), one request wide, and affects only GETs. Cached-then-fresh is not a
/// policy: it is two reads, which ``FizzyClient/observe(requestOptions:_:)``
/// composes. On any other method the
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

/// One emission of ``FizzyClient/observe(requestOptions:_:)`` (basecamp-sdk
/// SPEC §13 "Cache Policy and Reactive Reads").
public struct Observed<Value: Sendable>: Sendable {
    /// Where the value came from.
    public enum Source: Sendable, Equatable {
        /// Read from the store without a request.
        case cache
        /// Read over the network (possibly revalidated by a 304).
        case network
    }

    /// The value the read returned.
    public let value: Value
    /// Where it came from.
    public let source: Source
    /// For a network emission: every GET of the read was a 304 answered from
    /// the store, or, under an app executor, came back 2xx with
    /// `ExecutorResponse/notModified` set, so the bodies it was built from are
    /// what the store held when each GET was sent. That is usually the cache
    /// emission's value, but not always: another read can refresh the store
    /// between the passes, and the 304 then confirms the newer entry. Skip a
    /// redraw on it only if this stream's cache emission was rendered and
    /// nothing else wrote the store meanwhile; when unsure, render. False for
    /// a read that sent nothing, one with a GET that failed or was answered
    /// from the cache without a request, and always false for a cache
    /// emission.
    public let notModified: Bool

    public init(value: Value, source: Source, notModified: Bool) {
        self.value = value
        self.source = source
        self.notModified = notModified
    }
}

/// One emission of ``FizzyClient/observePages(requestOptions:_:)``
/// (basecamp-sdk SPEC §13 "Reactive reads").
public struct ObservedPages<Item: Sendable>: Sendable {
    /// Where the pages came from.
    public typealias Source = Observed<[Page<Item>]>.Source

    /// The pages read, in walk order. A cache emission holds the stored
    /// prefix of the walk; a network emission, the whole walk.
    public let pages: [Page<Item>]
    /// Where they came from.
    public let source: Source
    /// Whether the last page has no `next`: the pages are the whole list.
    /// False for a walk cut short by the client's `maxPages`.
    public let complete: Bool
    /// For a network emission: every page's request was a revalidation, by
    /// `Observed/notModified`'s rule, so the pages' items are what the store
    /// held when each page's GET was sent, not necessarily the cache
    /// emission's (see `Observed/notModified`). It speaks for the bodies only: a 304 may carry a new `Link` or
    /// `X-Total-Count`, so take `next` and `totalCount` from these pages
    /// even when it is set. Always false for a cache emission.
    public let notModified: Bool

    public init(pages: [Page<Item>], source: Source, complete: Bool, notModified: Bool = false) {
        self.pages = pages
        self.source = source
        self.complete = complete
        self.notModified = notModified
    }
}

/// What one observe network pass saw: every GET's outcome, and how many of
/// them were a revalidation — a 304 the ETag store answered, or an app
/// executor's 2xx with `ExecutorResponse/notModified` set. `allNotModified`
/// is true only when there was at least one and every one was (a walk whose
/// every page came back 304). `HTTPClient/send(_:)` is the only writer: one
/// entry per call, from how the call ended.
final class Revalidation: @unchecked Sendable {
    @TaskLocal static var current: Revalidation?

    private let lock = NSLock()
    private var responses = 0
    private var notModified = 0

    static func record(notModified: Bool) {
        current?.add(notModified: notModified)
    }

    private func add(notModified wasNotModified: Bool) {
        lock.withLock {
            responses += 1
            if wasNotModified { notModified += 1 }
        }
    }

    var allNotModified: Bool {
        lock.withLock { responses > 0 && notModified == responses }
    }
}

extension FizzyClient {
    /// Reads cached-then-fresh: yields what the store holds, then what the
    /// server says (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads").
    ///
    /// `read` is any read — a generated operation, a page sibling — that
    /// passes the options it is handed to every call it makes. A read that
    /// drops them sends its cache pass over the network, so don't observe one:
    ///
    /// ```swift
    /// for try await update in client.observe({ options in
    ///     try await client.boards.get(accountId: "999", boardId: "1", requestOptions: options)
    /// }) {
    ///     board = update.value
    /// }
    /// ```
    ///
    /// With an app executor (`FizzyClient/init(executor:userAgent:config:hooks:)`),
    /// the first pass runs under `.cacheOnly` — one `execute` per request,
    /// carrying the policy in its options and `Cache-Control: only-if-cached` —
    /// and emits only if it succeeds: the executor's `ExecutorError.cacheMiss`
    /// or a 504 means nothing was stored. The second runs under `.networkOnly`,
    /// so a cache beneath it revalidates with the origin and stores the answer,
    /// and always emits, or ends the stream with its error after the cached
    /// emission. Under the default stack with the ETag cache on
    /// (`FizzyConfig/enableCache`), that cache is the store: the first pass is
    /// answered from it without a send, or is a miss, and a network emission
    /// whose every request the origin answered 304 from that store has
    /// `notModified` set. Under an app executor it is set when every GET
    /// `execute` of the pass returned a 2xx with `ExecutorResponse/notModified`
    /// set; one fresh answer, or an executor that leaves the flag false, makes
    /// it false. With neither there is no store, so there is one network
    /// emission: an `only-if-cached` sent to the origin could come back fresh
    /// and be labelled `.cache`. That emission's request still carries
    /// `Cache-Control: no-cache`, as any `.networkOnly` GET does. The options
    /// handed to `read` are `requestOptions` with the policy key replaced.
    /// Cancelling the iterating task, or dropping the stream, cancels the read
    /// in flight. Each pass is an ordinary call, so it fires the hooks any call
    /// does and nothing more.
    public func observe<T: Sendable>(
        requestOptions: RequestOptions = .init(),
        _ read: @escaping @Sendable (RequestOptions) async throws -> T
    ) -> AsyncThrowingStream<Observed<T>, any Error> {
        let hasCache = httpClient.appExecutor != nil || httpClient.hasStore
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if hasCache {
                        do {
                            let cached = try await read(requestOptions.with(CachePolicy.Key.self, .cacheOnly))
                            continuation.yield(Observed(value: cached, source: .cache, notModified: false))
                        } catch {
                            // A miss, a corrupt entry, anything: no cache
                            // emission. Cancellation is still cancellation.
                            try Task.checkCancellation()
                        }
                    }
                    try Task.checkCancellation()
                    // The ETag cache answers a 304 with its stored 200; the
                    // log records that, so the emission can say notModified.
                    let log = Revalidation()
                    let fresh = try await Revalidation.$current.withValue(log) {
                        try await read(requestOptions.with(CachePolicy.Key.self, .networkOnly))
                    }
                    continuation.yield(Observed(value: fresh, source: .network, notModified: log.allNotModified))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Reads a list cached-then-fresh, a page at a time: yields the walk's
    /// stored prefix, then the whole walk from the server (basecamp-sdk SPEC
    /// §13 "Reactive reads", `observePages`).
    ///
    /// `readPage` is a page sibling called with a continuation (nil for the
    /// first page) and the options to pass on:
    ///
    /// ```swift
    /// for try await update in client.observePages({ continuation, options in
    ///     try await client.boards.listPage(
    ///         accountId: "999", continuation: continuation, requestOptions: options)
    /// }) {
    ///     boards = update.pages.flatMap(\.items)
    /// }
    /// ```
    ///
    /// The cache pass runs, as ``observe(requestOptions:_:)``'s does, only
    /// with an app executor or the ETag cache: it reads page after page under
    /// `.cacheOnly` and stops at the first miss or error, so a miss on page 2
    /// still yields page 1, with `complete` false. Nothing stored, nothing
    /// yielded. The network pass walks from the first page under
    /// `.networkOnly` and always yields, or ends the stream with its error
    /// after any cache emission. Both passes stop after the client's
    /// `maxPages`, and in both `complete` is whether the last page read had no
    /// `next`: a walk cut short by the cap is not complete. The network
    /// emission's `notModified` is observe's, over every page's request.
    /// Cancelling the iterating task, or dropping the stream, cancels the
    /// read in flight.
    public func observePages<Item: Sendable>(
        requestOptions: RequestOptions = .init(),
        _ readPage: @escaping @Sendable (String?, RequestOptions) async throws -> Page<Item>
    ) -> AsyncThrowingStream<ObservedPages<Item>, any Error> {
        let hasCache = httpClient.appExecutor != nil || httpClient.hasStore
        let maxPages = max(config.maxPages, 1)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if hasCache {
                        let cacheOnly = requestOptions.with(CachePolicy.Key.self, .cacheOnly)
                        var hits: [Page<Item>] = []
                        var next: String?
                        repeat {
                            // A page that returned as cancellation arrived
                            // ends the walk: no further page is read.
                            try Task.checkCancellation()
                            do {
                                hits.append(try await readPage(next, cacheOnly))
                            } catch {
                                // A miss, a corrupt entry, anything: the prefix
                                // so far stands. Cancellation is still cancellation.
                                try Task.checkCancellation()
                                break
                            }
                            next = hits.last?.next
                        } while next != nil && hits.count < maxPages
                        if let last = hits.last {
                            continuation.yield(ObservedPages(pages: hits, source: .cache, complete: last.next == nil))
                        }
                    }
                    try Task.checkCancellation()
                    let networkOnly = requestOptions.with(CachePolicy.Key.self, .networkOnly)
                    var pages: [Page<Item>] = []
                    var next: String?
                    // Every page's request counts, as observe's do.
                    let log = Revalidation()
                    try await Revalidation.$current.withValue(log) {
                        repeat {
                            try Task.checkCancellation()
                            pages.append(try await readPage(next, networkOnly))
                            next = pages.last?.next
                        } while next != nil && pages.count < maxPages
                    }
                    continuation.yield(ObservedPages(
                        pages: pages, source: .network, complete: pages.last?.next == nil,
                        notModified: log.allNotModified))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
