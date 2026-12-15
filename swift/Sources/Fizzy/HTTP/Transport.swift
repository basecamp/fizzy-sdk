import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Abstraction over URL loading for testability.
///
/// Production code uses `URLSessionTransport`; tests use `MockTransport`.
public protocol Transport: Sendable {
    /// Loads data for the given request.
    ///
    /// - Parameter request: The URL request to execute.
    /// - Returns: A tuple of the response data and URL response.
    func data(for request: URLRequest) async throws -> (Data, URLResponse)

    /// Loads data for the given request, with the call's per-call
    /// ``RequestOptions``: the values the caller attached, unread by the SDK.
    /// Called on every request an operation sends — each retry attempt and
    /// every page of a walk. The default forwards to `data(for:)`, so a
    /// transport that has no use for options needs nothing new.
    ///
    /// - Parameters:
    ///   - request: The request, already carrying the caller's headers and
    ///     after `RequestOptions/configure` ran.
    ///   - requestOptions: The call's options, values untouched.
    func data(for request: URLRequest, requestOptions: RequestOptions) async throws -> (Data, URLResponse)

    /// The transport an upload's storage hop rides: the PUT of a file's bytes
    /// to the `direct_upload.url` Active Storage answered a create with
    /// (`UploadsService/upload(accountId:file:filename:contentType:progress:requestOptions:)`).
    ///
    /// That PUT is not an API request. Its URL authenticates it (a presigned
    /// query, or a Disk service token), and it must carry no client
    /// credential, even on the API's own origin. So by default it does not go
    /// through this transport at all: whatever this transport adds to a
    /// request (an `Authorization` header, a cookie, a session's default
    /// headers) would reach the storage host. The default returns a transport
    /// the SDK owns, on a `URLSession` with no default headers, no cookie or
    /// credential storage, no `URLCache` and no app `URLProtocol`s, which
    /// follows no redirect. `URLSessionTransport(session:)` returns one derived
    /// from its session's configuration (see there).
    ///
    /// Return your own only when the storage hop must ride your networking
    /// stack (a pinned or mTLS session, a proxy, a test double), and then one
    /// that adds nothing to a request and follows no redirect: the SDK calls
    /// only its `data(for:)`, with the PUT exactly as it should be sent.
    /// Returning `self` is right only for a transport that adds nothing itself.
    var storageTransport: any Transport { get }
}

extension Transport {
    public func data(for request: URLRequest, requestOptions: RequestOptions) async throws -> (Data, URLResponse) {
        try await data(for: request)
    }

    /// The SDK's own bare storage transport, shared by every client; see the
    /// requirement.
    public var storageTransport: any Transport { StorageTransport.shared }
}

/// Production transport that delegates to `URLSession`.
///
/// `URLSessionTransport()` sends over the SDK's own session (`defaultSession`),
/// not `URLSession.shared`: no cookie store, so nothing an app or a web view put
/// in `HTTPCookieStorage.shared` rides beside the auth strategy's credential,
/// and no `URLCache`, so the SDK's ETag cache is the only cache. A session you
/// pass keeps its own configuration, cookie store included.
public struct URLSessionTransport: Transport, Sendable {
    private let session: URLSession
    /// The storage hop's transport derived from `session`, built on first
    /// use; nil for `init()`, whose storage hop rides the SDK's shared bare
    /// session. A reference, so copies of this transport share one.
    let derivedStorage: DerivedStorageTransport?

    /// Sends over the SDK's own session (`defaultSession`).
    public init() {
        self.session = Self.defaultSession
        self.derivedStorage = nil
    }

    public init(session: URLSession) {
        self.session = session
        self.derivedStorage = DerivedStorageTransport(from: session)
    }

    /// An upload's storage hop (`Transport/storageTransport`): a session built
    /// from this transport's session's configuration with its request-level
    /// layers removed (no `httpAdditionalHeaders`, no cookie storage, no
    /// credential storage, no `URLCache`, no app `URLProtocol`s) and no
    /// delegate, following no redirect. Proxy, TLS settings and timeouts carry
    /// over. The session's delegate does not: a session that pins certificates
    /// or presents a client identity loses that on the storage hop. To keep
    /// it, wrap this transport in your own conformer and return a transport
    /// over a session with your delegate that adds nothing to a request.
    ///
    /// `URLSessionTransport()` returns the SDK's shared bare session.
    public var storageTransport: any Transport {
        derivedStorage?.transport ?? StorageTransport.shared
    }

    /// One session for every `URLSessionTransport()` (a session per transport
    /// would never be invalidated): `URLSessionConfiguration.default` with
    /// cookies off (none stored, none sent, none accepted) and no `URLCache`.
    /// The auth strategy is the only source of a credential: `CookieAuth`
    /// sets its `Cookie` header itself, and `MagicLinkFlow` sends its cookie
    /// explicitly. No credential storage either: a credential an app stored
    /// in `URLCredentialStorage.shared` never answers the API's auth
    /// challenge in the strategy's place.
    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        #if canImport(FoundationNetworking)
        return URLSession(configuration: configuration, delegate: TaskRouter(), delegateQueue: nil)
        #else
        return URLSession(configuration: configuration)
        #endif
    }()

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await data(for: request, requestOptions: RequestOptions())
    }

    /// Loads an API request, following a GET's or HEAD's redirect only while it
    /// stays on the request's origin (a write's redirect is never followed: its
    /// 3xx is the answer), and sending each followed hop as the SDK sends the first:
    /// rebuilt from the SDK's request (its credential and every other
    /// property), then the caller's
    /// ``RequestOptions/headers``, then ``RequestOptions/configure`` with its
    /// origin and method checks. A `configure` that signs or derives a header
    /// from the URL so signs each hop's own URL. A hop `configure` moves off its
    /// origin or method is not followed, and its `usage` error is thrown.
    public func data(for request: URLRequest, requestOptions: RequestOptions) async throws -> (Data, URLResponse) {
        // A task-level delegate refuses a redirect that leaves the request's origin, or
        // carries userinfo, so the redirect response comes back as the answer and
        // HTTPClient refuses it; it hands back a write's same-origin redirect the same
        // way, which HTTPClient maps as the status it is. URLSession would otherwise follow it stripping only
        // Authorization: a Cookie, or any header an AuthStrategy set, went with it. A
        // task delegate shadows the session delegate only for the callbacks it
        // implements, so the caller's own still handles auth challenges and pinning.
        // It also reads the body as it arrives, stopping at `ResponseLimits`, and
        // bounds an API request's attempt as a whole (`BoundedLoad`).
        // A caller cancelled already sends nothing.
        try Task.checkCancellation()
        let load = BoundedLoad(requestOptions: requestOptions)
        // One answer or one error. The stream ends when the caller's task is
        // cancelled, which cancels the load (`onTermination`).
        let answers = AsyncThrowingStream<(Data, URLResponse), any Error> { continuation in
            #if canImport(FoundationNetworking)
            // swift-corelibs-foundation routes a task's answer and body to its
            // session's delegate, whatever the task's, and consults `task.delegate`
            // only for a redirect. The SDK's own session has a delegate that hands
            // each task's callbacks to its load, so the read stops at the limit
            // there too. A session of the app's has none of ours: its task
            // buffers the whole body, which HTTPClient then holds to the limits.
            let router = session.delegate as? TaskRouter
            let task = router == nil
                ? session.dataTask(with: request) { data, response, error in
                    load.ended(response.map { (data ?? Data(), $0) }, error)
                }
                : session.dataTask(with: request)
            router?.route(task, to: load)
            #else
            let task = session.dataTask(with: request)
            #endif
            task.delegate = load
            load.begin(task, continuation, deadline: (request as NSURLRequest).timeoutInterval)
            continuation.onTermination = { _ in load.ended(nil, URLError(.cancelled), cancelling: true) }
            task.resume()
        }
        for try await answer in answers {
            if let refusal = load.refusal { throw refusal }
            return answer
        }
        throw URLError(.cancelled)
    }
}

#if canImport(FoundationNetworking)
/// The SDK's own session's delegate on corelibs, which hands each task's answer,
/// body and end to the `BoundedLoad` reading it (see `URLSessionTransport`).
final class TaskRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    // Guarded by `lock`.
    private var loads: [Int: BoundedLoad] = [:]

    func route(_ task: URLSessionTask, to load: BoundedLoad) {
        lock.withLock { loads[task.taskIdentifier] = load }
    }

    private func load(_ task: URLSessionTask, ending: Bool = false) -> BoundedLoad? {
        lock.withLock { ending ? loads.removeValue(forKey: task.taskIdentifier) : loads[task.taskIdentifier] }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let load = load(dataTask) else { return completionHandler(.allow) }
        load.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        load(dataTask)?.urlSession(session, dataTask: dataTask, didReceive: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        load(task, ending: true)?.urlSession(session, task: task, didCompleteWithError: error)
    }
}
#endif

/// One API request's task: its redirects, its body and its deadline.
///
/// Follows a redirect only while it stays on the origin of the task's first request
/// and carries no userinfo, and only for a GET or HEAD, applying the call's request
/// options to each hop it follows. A redirect of any other method is handed back
/// unfollowed on every origin (basecamp-sdk SPEC §13 "Redirect Handling"): a 307 or
/// 308 would resend the write to a resource the caller never named, and a 301, 302
/// or 303 would turn it into a GET whose answer reads as the write's. The client
/// then maps the 3xx as any status: `api_error` with its status and request id.
///
/// Reads the body as it arrives, only to `ResponseLimits`: a success body declared
/// or grown past its limit ends the task and fails as `ResponseLimits/tooLarge(_:)`;
/// an error body is read to its limit and what was read is the answer, which
/// `ResponseLimits/bounded(_:)` cuts to the limit. On corelibs
/// the body reaches it through the session's delegate queue, which puts no
/// backpressure on the socket: on a link faster than that queue, more is read
/// (and dropped) before the task's cancel lands.
///
/// For a request the SDK sends (one carrying a redirect base), ends the attempt
/// at the request's `timeoutInterval` as a whole, as `URLError(.timedOut)`:
/// URLSession's own timer is only an idle one. An upload's storage PUT carries
/// no redirect base, so a large upload is never cut off by it.
///
/// Answers the load's stream once: on completion, at a limit, at the deadline or
/// on the caller's cancellation, whichever is first.
final class BoundedLoad: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let requestOptions: RequestOptions
    private let lock = NSLock()
    // Guarded by `lock`: the callbacks run on the session's delegate queue.
    private var storedRefusal: (any Error)?
    // Guarded by `lock`: the SDK's request the next hop is rebuilt from,
    // advanced on each hop followed, so every hop of a chain starts from the
    // SDK's request, never from what the caller's headers or `configure` made
    // of the hop before.
    private var base: RequestOptions.RedirectBase?
    // Guarded by `lock`: the attempt, until it ends.
    private var continuation: AsyncThrowingStream<(Data, URLResponse), any Error>.Continuation?
    private var task: URLSessionTask?
    private var deadline: Task<Void, Never>?
    private var done = false
    private var response: URLResponse?
    private var body = Data()

    init(requestOptions: RequestOptions) {
        self.requestOptions = requestOptions
        self.base = requestOptions.redirectBase
    }

    /// Why a hop was not followed, when `configure` refused it.
    var refusal: (any Error)? { lock.withLock { storedRefusal } }

    /// Holds the task and the stream it answers on, and arms the deadline.
    func begin(
        _ task: URLSessionTask, _ continuation: AsyncThrowingStream<(Data, URLResponse), any Error>.Continuation,
        deadline seconds: TimeInterval
    ) {
        lock.withLock {
            self.task = task
            self.continuation = continuation
            // Only a request the SDK sends carries a redirect base.
            guard requestOptions.redirectBase != nil, seconds > 0, seconds.isFinite else { return }
            deadline = Task {
                guard (try? await Task.sleep(nanoseconds: HTTPClient.sleepNanoseconds(seconds))) != nil else { return }
                ended(nil, URLError(.timedOut), cancelling: true)
            }
        }
    }

    /// Ends the attempt with `answer`, or else `error`, once: a later end is
    /// dropped. Cancels the task when asked.
    func ended(_ answer: (Data, URLResponse)?, _ error: (any Error)?, cancelling: Bool = false) {
        lock.lock()
        let task = cancelling ? self.task : nil
        let continuation = done ? nil : self.continuation
        let deadline = self.deadline
        done = true
        self.continuation = nil
        self.deadline = nil
        lock.unlock()
        deadline?.cancel()
        if let answer, error == nil {
            continuation?.yield(answer)
            continuation?.finish()
        } else {
            continuation?.finish(throwing: error ?? FizzyError.network(message: "Invalid response type", cause: nil))
        }
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let target = request.url?.absoluteString
        let original = task.originalRequest?.url?.absoluteString
        let follows = if let target, let original {
            isSameOrigin(target, original) && !carriesUserinfo(target)
        } else {
            false
        }
        // The origin checks come first, so `configure` never sees a URL off the origin,
        // and an off-origin or userinfo Location stays the client's usage refusal for
        // every method. Then a write's redirect is not followed, on the origin either:
        // the 3xx is its answer. The method is the task's first request's, since
        // URLSession's `request` already turned a 301, 302 or 303 into a GET.
        let method = task.originalRequest?.httpMethod?.uppercased() ?? "GET"
        guard follows, method == "GET" || method == "HEAD" else {
            completionHandler(nil)
            return
        }
        let hop: URLRequest?
        do {
            hop = try lock.withLock {
                var (next, nextBase) = try requestOptions.redirectHop(request, from: base)
                base = nextBase
                // The SDK's validator names the first URL's cache entry, not
                // this hop's: a 304 here would be answered with a body this
                // URL never served.
                if requestOptions.dropsSDKValidatorOnRedirect {
                    next.setValue(nil, forHTTPHeaderField: "If-None-Match")
                }
                return next
            }
        } catch {
            lock.withLock { storedRefusal = error }
            hop = nil
        }
        if hop != nil { requestOptions.redirectWitness?.markFollowed() }
        completionHandler(hop)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.withLock { self.response = response }
        // Refused on the declared length alone, before the body is read. An
        // error body is read to its limit whatever it declares; a HEAD's or a
        // 304's length is no body's.
        if let http = response as? HTTPURLResponse, http.statusCode < 400, http.statusCode != 304,
           dataTask.originalRequest?.httpMethod != "HEAD",
           http.expectedContentLength > Int64(ResponseLimits.success) {
            ended(nil, ResponseLimits.tooLarge(http), cancelling: true)
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let http = done ? nil : (response ?? dataTask.response) as? HTTPURLResponse
        if http != nil { body.append(contentsOf: data) }
        let kept = body
        lock.unlock()
        guard let http else { return }
        // Past the limit the read stops: an error answer stands with what
        // was read, which HTTPClient cuts to the limit; a success answer is
        // refused.
        let limit = ResponseLimits.limit(http.statusCode)
        if limit == ResponseLimits.error, kept.count >= limit {
            ended((kept, http), nil, cancelling: true)
        } else if kept.count > limit {
            ended(nil, ResponseLimits.tooLarge(http), cancelling: true)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        // corelibs hands back a redirect it was told not to follow with no
        // answer callback: the task holds it.
        lock.lock()
        let answer = (response ?? task.response).map { (body, $0) }
        lock.unlock()
        ended(answer, error)
    }
}
