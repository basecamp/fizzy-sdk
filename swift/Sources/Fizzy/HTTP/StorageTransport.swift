import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The storage hop (`Transport/storageTransport`): the PUT of an upload's
// bytes to the `direct_upload.url` Active Storage answered a create with. It is
// not an API request, so it rides none of the API stack: no auth strategy, no
// request executor, no hooks, no ETag cache, no redirect. What carries it is a
// bare URLSession that adds nothing to a request: the SDK's shared one, or one
// derived from an app's session with the request-level layers removed.

/// A session configuration for the storage hop: `base` with every layer that
/// can add something to a request removed (default headers, cookies, stored
/// credentials, the URLCache, an app's `URLProtocol` classes). The proxy, TLS
/// settings and timeouts carry over.
func storageConfiguration(from base: URLSessionConfiguration) -> URLSessionConfiguration {
    // swiftlint:disable:next force_cast
    let configuration = base.copy() as! URLSessionConfiguration
    configuration.httpAdditionalHeaders = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    // The platform's own handlers only: an app's URLProtocol class can add
    // headers to every request it loads.
    configuration.protocolClasses = URLSessionConfiguration.default.protocolClasses
    // URLSession's own timers, set past the SDK's bounds so the storage
    // watchdog (`StorageWatchdog`) speaks first, whatever an app's session
    // had: its idle timer a backstop above the stall bound, and its
    // whole-task timer as long as the platform's default, since the hop is
    // never bounded as a whole. Each request sets its idle timer too.
    configuration.timeoutIntervalForRequest = StorageBounds.stall + StorageBounds.idleBackstop
    configuration.timeoutIntervalForResource = StorageBounds.resource
    return configuration
}

// MARK: - Bounds

/// The storage hop's bounds (README "Uploads"). Every phase in which no bytes
/// move is bounded; the hop as a whole is not, so a large file on a slow link
/// still goes. Constants, not configuration: the conformance runner and the
/// tests shorten the stall bound through `HTTPClient/overrideStorageStall(_:)`.
package enum StorageBounds {
    /// How long a PUT attempt may go with no bytes moving before it fails as
    /// a retryable network error: no body bytes taken by the transport, no
    /// answer once the body is sent, or no answer-body bytes delivered.
    package static let stall: TimeInterval = 120
    /// The bound before the first body byte is reported sent: TCP connect
    /// (30 s), TLS handshake (10 s) and a proxy's CONNECT, as one budget,
    /// since URLSession reports none of them apart. Only for a non-empty
    /// body: an empty PUT reports no body progress at all.
    package static let connect: TimeInterval = 40
    /// How far past the stall bound URLSession's own idle timer
    /// (`URLRequest.timeoutInterval`) is set: a backstop, never the bound.
    package static let idleBackstop: TimeInterval = 60
    /// `timeoutIntervalForResource` on the storage session: the platform's
    /// default (7 days), set explicitly over an app's own. Still a whole-task
    /// cap, the one URLSession can't be without.
    package static let resource: TimeInterval = 7 * 24 * 60 * 60
}

/// A client's stall bound, shortened only by the conformance runner and tests.
final class StorageStallOverride: @unchecked Sendable {
    private let lock = NSLock()
    // Guarded by `lock`.
    private var stored = StorageBounds.stall

    var value: TimeInterval {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// The storage hop's transport: one `URLSession` sending each request as given
/// and following no redirect (a 3xx comes back as the answer). Its own storage
/// hop is itself.
package final class StorageTransport: Transport, @unchecked Sendable {
    /// The SDK's own, for every transport that names none. Never invalidated,
    /// like `URLSessionTransport.defaultSession`.
    static let shared = StorageTransport(
        session: URLSession(configuration: storageConfiguration(from: .default)), owned: false)

    package let session: URLSession
    private let owned: Bool
    /// Whether a task delegate of this session hears the answer's arrival and
    /// the task's end, which the upload's watchdog needs to time each phase
    /// apart. Not on swift-corelibs-foundation, which routes those to the
    /// session's delegate whatever the task's: there the upload is timed as
    /// an app's transport is, by its reads of the body (README "Uploads").
    package let delegatesAnswer: Bool

    #if canImport(FoundationNetworking)
    static let platformDelegatesAnswer = false
    #else
    static let platformDelegatesAnswer = true
    #endif

    /// `owned`: invalidate the session when this transport goes.
    /// `delegatesAnswer` is the platform's, set otherwise only by tests.
    init(session: URLSession, owned: Bool, delegatesAnswer: Bool = StorageTransport.platformDelegatesAnswer) {
        self.session = session
        self.owned = owned
        self.delegatesAnswer = delegatesAnswer
    }

    deinit {
        // Lets a task still running finish; none can start, since whoever
        // started one holds this transport until it ends.
        if owned { session.finishTasksAndInvalidate() }
    }

    package var storageTransport: any Transport { self }

    package func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await send(request, onSent: nil, reopen: nil)
    }

    /// Sends `request` following no redirect. `onSent` hears the bytes sent so
    /// far, as URLSession reports them; `reopen` answers URLSession's request
    /// for a fresh body stream (a resend inside one attempt), from byte zero.
    package func send(
        _ request: URLRequest,
        onSent: (@Sendable (Int64) -> Void)?,
        reopen: (@Sendable () -> InputStream?)?
    ) async throws -> (Data, URLResponse) {
        let delegate = StorageTaskDelegate(onSent: onSent, reopen: reopen)
        #if canImport(FoundationNetworking)
        // As URLSessionTransport does on corelibs: `data(for:delegate:)` there
        // keeps the delegate for body callbacks only, and a redirect consults
        // `task.delegate`, so the task is built here and its delegate set
        // before it resumes.
        let pending = StoragePendingTask()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let response {
                        continuation.resume(returning: (data ?? Data(), response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                task.delegate = delegate
                pending.resume(task)
            }
        } onCancel: {
            pending.cancel()
        }
        #else
        return try await session.data(for: request, delegate: delegate)
        #endif
    }
}

/// The storage hop's transport derived from an app's `URLSession`, built on
/// first use so a transport that never uploads builds no session. One per
/// `URLSessionTransport` (copies share it), invalidated when the last copy goes.
final class DerivedStorageTransport: @unchecked Sendable {
    private let base: URLSession
    private let lock = NSLock()
    // Guarded by `lock`.
    private var built: StorageTransport?

    init(from base: URLSession) { self.base = base }

    /// Whether the session has been built: false until an upload first sends.
    var isBuilt: Bool { lock.withLock { built != nil } }

    var transport: StorageTransport {
        lock.withLock {
            if let built { return built }
            let made = StorageTransport(
                session: URLSession(configuration: storageConfiguration(from: base.configuration)), owned: true)
            built = made
            return made
        }
    }
}

/// Refuses every redirect (the 3xx is the answer), reports body progress, and
/// hands URLSession a fresh body stream when it asks for one.
private final class StorageTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onSent: (@Sendable (Int64) -> Void)?
    private let reopen: (@Sendable () -> InputStream?)?

    init(onSent: (@Sendable (Int64) -> Void)?, reopen: (@Sendable () -> InputStream?)?) {
        self.onSent = onSent
        self.reopen = reopen
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // The storage host doesn't get to choose a further destination for
        // the bytes: never followed, whatever the origin.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onSent?(totalBytesSent)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void
    ) {
        completionHandler(reopen?())
    }
}

#if canImport(FoundationNetworking)
/// The data task `StorageTransport` started, so a cancelled Swift task cancels
/// it, whichever of the two comes first.
private final class StoragePendingTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func resume(_ task: URLSessionDataTask) {
        let cancelled = lock.withLock {
            self.task = task
            return self.cancelled
        }
        task.resume()
        if cancelled { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}
#endif
