import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import CoreFoundation

// The two-hop download (README "Downloads"): a hand-written composite, the
// SDK's one sanctioned download, ported from Go's UploadsService.Download
// (go/pkg/fizzy/download.go), itself basecamp-sdk's AccountClient.DownloadURL
// on Fizzy's Active Storage blob URLs. Hop 1 is an API request through the
// client's executor (`DefaultExecutor` refuses it), or with none is
// `performDownloadHop` below, kept out of core so that an app that never
// downloads links none of it. Hop 2 rides the storage transport the upload's
// PUT rides (`Transport/storageTransport`), bounded by the upload's watchdog
// (`StorageWatchdog`). Where Swift departs from Go:
//
// - The body is a `DownloadBody`, an `AsyncSequence` of `Data` chunks the
//   caller reads and closes.
// - Hop 1's body is whole: `Transport` answers with `Data`, so a URL that
//   answers 2xx with the file itself (no redirect) is read into memory before
//   `download` returns. Its bound is `FizzyConfig/timeoutInterval` as
//   URLSession's idle timer (no byte for that long), not a timer stopped at
//   the answer's headers.
// - URLSession reports no connection apart from the answer, so the 40-second
//   connect bound can't be told apart: until the answer comes, connecting and
//   waiting share the stall bound. URLSession may also hold the answer back
//   until the body's first bytes (without a Content-Type, its first 512, for
//   sniffing); that time counts as waiting for the answer.
// - Hop 2 streams only on the SDK's own storage session where its task
//   delegate hears the answer and the body (Darwin). Over corelibs' session
//   it is read whole, bounded by URLSession's idle timer at the stall bound;
//   over a storage transport of the app's own it is read whole and timed as a
//   whole, from the handover to the answer, by the stall bound.

/// A downloaded file (`UploadsService/download(_:)`).
public struct DownloadResult: Sendable {
    /// The file's bytes, as chunks. Read it, then close it (`DownloadBody/close()`),
    /// read or not.
    public let body: DownloadBody
    /// The answer's `Content-Type`, empty when it named none.
    public let contentType: String
    /// The file's length in bytes, -1 when unknown. A body read whole (a
    /// 2xx on hop 1, or hop 2 on a transport that answers whole) reports the
    /// bytes it holds, not the header: Foundation decodes a gzip answer but
    /// keeps its compressed `Content-Length`. A streamed hop 2 reports the
    /// answer's `Content-Length`.
    public let contentLength: Int64
    /// The URL's last non-empty path segment, percent-decoded once, or
    /// "download" when there is none or it would name a directory (empty,
    /// ".", "..", or holding a "/" or "\\").
    public let filename: String
}

/// A downloaded file's bytes, read as `Data` chunks in order:
///
/// ```swift
/// for try await chunk in result.body { handle.write(chunk) }
/// ```
///
/// A chunk comes as soon as the network delivers it; a read that has to wait
/// for one is bounded by the download's stall bound (a retryable
/// `FizzyError/network(message:cause:)` naming the phase), and time spent
/// between reads is not counted. Cancelling the reading task ends the
/// download (`CancellationError`). Close it when done, read or not; it is
/// closed when it goes, too.
public final class DownloadBody: AsyncSequence, Sendable {
    public typealias Element = Data

    private let source: any DownloadSource

    init(source: any DownloadSource) { self.source = source }

    /// A body already read whole.
    convenience init(buffered data: Data) { self.init(source: BufferedDownload(data)) }

    deinit { source.close() }

    /// The next chunk, nil at the end of the file (and after `close()`).
    public func next() async throws -> Data? { try await source.next() }

    /// Ends the download: the transfer is cancelled if it still runs, and
    /// nothing more is read.
    public func close() { source.close() }

    /// Reads the rest of the file into memory, then closes the body.
    public func data() async throws -> Data {
        defer { close() }
        var out = Data()
        while let chunk = try await next() { out.append(chunk) }
        return out
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        let body: DownloadBody
        public mutating func next() async throws -> Data? { try await body.next() }
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(body: self) }
}

/// Where a `DownloadBody`'s chunks come from.
protocol DownloadSource: Sendable {
    func next() async throws -> Data?
    func close()
}

/// A body already in memory: one chunk, then the end.
final class BufferedDownload: DownloadSource, @unchecked Sendable {
    private let lock = NSLock()
    // Guarded by `lock`.
    private var data: Data?

    init(_ data: Data) { self.data = data.isEmpty ? nil : data }

    func next() async throws -> Data? {
        try Task.checkCancellation()
        return lock.withLock {
            defer { data = nil }
            return data
        }
    }

    func close() { lock.withLock { data = nil } }
}

extension UploadsService {
    /// Downloads a file Fizzy serves behind an authenticated URL: a rich-text
    /// attachment's `url` (a path, `/{account}/rails/active_storage/blobs/redirect/…`),
    /// an export's `download_url`, or any other blob URL on the API. The URL
    /// names the account itself; none is added.
    ///
    /// `url` is a path beginning with a single `/`, resolved against the base
    /// URL, or an absolute `http` or `https` URL, whose origin is replaced by
    /// the base URL's (its path and query are kept, its fragment dropped).
    /// Anything else is a `FizzyError/usage(message:hint:)` before any request.
    ///
    /// Hop 1 is an authenticated GET to that URL with the client's auth
    /// strategy and `User-Agent` and nothing else: no JSON headers, no ETag
    /// cache, no redirect followed. It is resent on a network error and on
    /// 429, 502, 503 and 504 under the client's retry setting (`Retry-After`
    /// honoured); a 500 is not, and is not retryable. Under a
    /// `RequestExecutor` it is one `execute` (its `ExecutorRequest/retryPolicy`
    /// excludes 500), and an executor that followed the redirect has fetched
    /// the file. `DefaultExecutor` sends no downloads: under it, or a wrapper
    /// that hands it the request, this is `FizzyError/usage(message:hint:)`
    /// before any request. Request hooks see its URL as its origin alone.
    ///
    /// A redirect is hop 2's target. A redirect to Fizzy's sign-in
    /// (`/session` or `/session/…` on the API's origin) is
    /// `FizzyError/auth(message:hint:requestId:)`. A `Location` that is
    /// missing, doesn't parse, carries a username or password, or isn't
    /// `https` (plain `http` only where the base URL's policy allows it) is
    /// `FizzyError/api(message:httpStatus:hint:requestId:retryable:)` with the
    /// redirect's status, rendering none of it. A 2xx is the file itself, but
    /// on the client's transport one answered from another URL than hop 1's
    /// (a transport of the app's that followed the redirect itself) is
    /// `FizzyError/usage(message:hint:)`: a download needs a transport that
    /// hands redirects back. Any
    /// other status is mapped as for any request.
    ///
    /// Hop 2 is one GET to the redirect's target on the client's storage
    /// transport, whatever its origin: no credentials, no executor, no hooks,
    /// nothing but the `User-Agent`. It is never resent and follows no
    /// redirect ("redirect N on the signed download hop is not followed"); a
    /// non-2xx is "download failed with status N", its body unread. It is
    /// bounded wherever no bytes move, never as a whole: two minutes to
    /// connect and answer (URLSession reports no connection apart from the
    /// answer), and two minutes for a read of the body to get a byte, the
    /// clock running only while a read waits. A stall is a retryable
    /// `FizzyError/network(message:cause:)` naming the phase and the target's
    /// origin, from this call or from a read of the body. Over a storage
    /// transport of your own, which answers whole, the call is timed from the
    /// handover to its whole answer by the stall bound. No error or hook
    /// renders more of the target than its origin.
    public func download(_ url: String) async throws -> DownloadResult {
        let httpClient = accountClient.httpClient
        let config = accountClient.client.config
        let hooks = accountClient.client.hooks
        let target = try Self.downloadTarget(url, baseURL: config.baseURL)
        let filename = Self.downloadFilename(target)
        // Not a JSON request: the User-Agent alone, no cache directive.
        let request = ExecutorRequest(
            operation: Self.downloadOperation, method: "GET", url: target,
            headers: ["User-Agent": config.userAgent], body: nil, idempotent: true,
            requestOptions: RequestOptions(), kind: .operation(retryConfig: Self.downloadRetryPolicy(config)))
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await httpClient.send(request) {
                try await httpClient.performDownloadHop(request, config: config, hooks: hooks)
            }
        } catch {
            if HTTPClient.isCancellation(error) { throw CancellationError() }
            throw error
        }
        let status = response.statusCode
        if Self.redirectStatuses.contains(status) {
            let location = try Self.downloadLocation(response, target: target, config: config)
            return try await fetchSignedDownload(location, filename: filename, userAgent: config.userAgent)
        }
        if (200..<300).contains(status) {
            return DownloadResult(
                body: DownloadBody(buffered: data),
                contentType: response.value(forHTTPHeaderField: "Content-Type") ?? "",
                contentLength: Int64(data.count),
                filename: filename)
        }
        throw Self.downloadStatusError(status, data: data, response: response)
    }

    /// What hop 1's request says it is: `ExecutorRequest.isDownloadHop` knows
    /// it by the operation's name.
    static let downloadOperation = OperationInfo(
        service: "Uploads", operation: "UploadsDownload", resourceType: "upload", isMutation: false)

    /// Hop 1's policy: the client's attempts and backoff, resent on 429, 502,
    /// 503 and 504 and network errors. Never on 500: a server error is not
    /// resent.
    static func downloadRetryPolicy(_ config: FizzyConfig) -> RetryConfig {
        RetryConfig(
            maxAttempts: config.enableRetry ? RetryConfig.default.maxAttempts : 1,
            baseDelayMs: RetryConfig.default.baseDelayMs,
            backoff: RetryConfig.default.backoff, retryOn: [429, 502, 503, 504])
    }

    /// The statuses a download dispatches on (hop 1) or refuses (hop 2).
    static let redirectStatuses: Set<Int> = [301, 302, 303, 307, 308]

    /// The URL hop 1 requests: `raw` on the base URL's origin.
    static func downloadTarget(_ raw: String, baseURL: String) throws -> URL {
        guard !raw.isEmpty else { throw FizzyError.usage(message: "download URL is required", hint: nil) }
        let shape = "download URL must be a path or an absolute http or https URL"
        guard !raw.hasPrefix("//") else { throw FizzyError.usage(message: shape, hint: nil) }
        guard let parsed = URLComponents(string: raw) else {
            throw FizzyError.usage(message: "download URL does not parse", hint: nil)
        }
        let scheme = parsed.scheme?.lowercased()
        let absolute = (scheme == "http" || scheme == "https") && !(parsed.host ?? "").isEmpty
        let path = scheme == nil && parsed.host == nil && parsed.percentEncodedPath.hasPrefix("/")
        guard absolute || path else { throw FizzyError.usage(message: shape, hint: nil) }
        guard var rewritten = URLComponents(string: baseURL) else {
            throw FizzyError.usage(message: "Invalid base URL", hint: nil)
        }
        rewritten.percentEncodedPath = parsed.percentEncodedPath
        rewritten.percentEncodedQuery = parsed.percentEncodedQuery
        rewritten.fragment = nil
        guard let url = rewritten.url else { throw FizzyError.usage(message: "download URL does not parse", hint: nil) }
        return url
    }

    /// The last non-empty segment of the URL's path as sent, percent-decoded
    /// once (as is when it doesn't decode), or "download" when there is none
    /// or it would name a directory: empty, ".", "..", or holding a "/" or
    /// "\\" (an escaped one included, as in "%2e%2e%2fetc").
    static func downloadFilename(_ url: URL) -> String {
        let path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? ""
        guard let last = path.split(separator: "/", omittingEmptySubsequences: true).last else { return "download" }
        let segment = String(last)
        let decoded = segment.removingPercentEncoding ?? segment
        let namesDirectory = decoded.isEmpty || decoded == "." || decoded == ".."
            || decoded.contains("/") || decoded.contains("\\")
        return namesDirectory ? "download" : decoded
    }

    /// A hop-1 status that is neither a redirect nor a 2xx, mapped as for any
    /// request. A 500 is not retryable here: hop 1 never resends one.
    static func downloadStatusError(_ status: Int, data: Data, response: HTTPURLResponse) -> FizzyError {
        let mapped = FizzyError.fromHTTPResponse(
            status: status, data: data, headers: response.allHeaderFields as? [String: String] ?? [:],
            requestId: response.value(forHTTPHeaderField: "X-Request-Id"))
        return downloadNeverResent500(mapped)
    }

    /// A hop-1 error as the caller gets it: an api 500, whether a status
    /// mapped it or a transport of the app's threw it, is not retryable,
    /// since hop 1 never resends one.
    static func downloadNeverResent500(_ error: FizzyError) -> FizzyError {
        if case .api(let message, 500?, let hint, let requestId, _) = error {
            return .api(message: message, httpStatus: 500, hint: hint, requestId: requestId, retryable: false)
        }
        return error
    }

    /// Hop 1's redirect target, resolved against the URL it answered, or why
    /// it isn't followed. Nothing of the Location is rendered.
    static func downloadLocation(_ response: HTTPURLResponse, target: URL, config: FizzyConfig) throws -> URL {
        let status = response.statusCode
        let requestId = response.value(forHTTPHeaderField: "X-Request-Id")
        func refused(_ why: String) -> FizzyError {
            .api(message: "The download's redirect (HTTP \(status)) \(why); not followed",
                 httpStatus: status, hint: nil, requestId: requestId)
        }
        guard let location = response.value(forHTTPHeaderField: "Location"), !location.isEmpty else {
            throw refused("has no Location")
        }
        guard let resolved = URL(string: location, relativeTo: target)?.absoluteURL,
              var components = URLComponents(url: resolved, resolvingAgainstBaseURL: true)
        else { throw refused("names a Location that does not parse") }
        components.fragment = nil
        guard let url = components.url else { throw refused("names a Location that does not parse") }
        if carriesUserinfo(url.absoluteString) {
            throw refused("names a Location carrying a username or password")
        }
        let path = components.percentEncodedPath
        if isSameOrigin(url.absoluteString, config.baseURL), path == "/session" || path.hasPrefix("/session/") {
            // Fizzy answers a request it can't authenticate (a lapsed cookie
            // session) by redirecting to sign in: not the file.
            throw FizzyError.auth(
                message: "Authentication failed",
                hint: "Fizzy redirected the download to sign in: the session has expired or the credential isn't accepted",
                requestId: requestId)
        }
        guard let host = url.host, !host.isEmpty else { throw refused("does not name an https URL") }
        switch url.scheme?.lowercased() {
        case "https":
            return url
        case "http":
            do {
                try HTTPClient.requireSecureTransport(
                    url, allowInsecure: config.allowInsecure, developmentHosts: config.developmentHTTPHosts)
            } catch {
                throw refused("does not name an https URL")
            }
            return url
        default:
            throw refused("does not name an https URL")
        }
    }

    // MARK: Hop 2

    /// Hop 2: one GET to the signed target on the storage transport, with the
    /// `User-Agent` alone. Never resent, no redirect followed.
    func fetchSignedDownload(_ url: URL, filename: String, userAgent: String) async throws -> DownloadResult {
        let httpClient = accountClient.httpClient
        let transport = httpClient.storageTransport
        let stallLimit = httpClient.storageStallLimit
        let origin = Self.displayOrigin(url)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let own = transport as? StorageTransport

        if let own, own.delegatesAnswer {
            // Streamed: the watchdog bounds every phase, so URLSession's own
            // idle timer is set out of its way (it would count the caller's
            // time between reads).
            request.timeoutInterval = StorageBounds.resource
            let watchdog = StorageWatchdog(
                limit: stallLimit, connectLimit: nil, expected: 0, observesSends: true, phase: .connecting)
            let stream = StreamingDownload(watchdog: watchdog, origin: origin)
            let response: HTTPURLResponse
            do {
                response = try await stream.start(session: own.session, request: request)
            } catch {
                stream.close()
                throw Self.signedHopError(error, phase: watchdog.current, origin: origin)
            }
            let body = DownloadBody(source: stream)
            do {
                try Self.checkSignedAnswer(response, sentTo: url)
            } catch {
                body.close()  // its body is never read
                throw error
            }
            return DownloadResult(
                body: body, contentType: response.value(forHTTPHeaderField: "Content-Type") ?? "",
                contentLength: response.expectedContentLength >= 0 ? response.expectedContentLength : -1,
                filename: filename)
        }

        let data: Data
        let urlResponse: URLResponse
        let phase: StorageWatchdog.Phase
        if let own {
            // corelibs: the task delegate doesn't hear the answer apart from
            // the end, so the body is read whole, bounded by URLSession's idle
            // timer at the stall bound (whole seconds there).
            request.timeoutInterval = stallLimit.rounded(.up)
            phase = .connecting
            do {
                (data, urlResponse) = try await own.send(request, onSent: nil, reopen: nil)
            } catch {
                throw Self.signedHopError(error, phase: phase, origin: origin)
            }
        } else {
            // A transport of the app's own answers whole: the call is timed
            // from the handover to its answer, body and all.
            request.timeoutInterval = stallLimit + StorageBounds.idleBackstop
            let watchdog = StorageWatchdog(
                limit: stallLimit, connectLimit: nil, expected: 0, observesSends: false, phase: .awaiting)
            defer { watchdog.stop() }
            phase = .awaiting
            do {
                (data, urlResponse) = try await sendWatched(request, over: transport, watchdog: watchdog)
            } catch {
                throw Self.signedHopError(error, phase: phase, origin: origin)
            }
        }
        guard let response = urlResponse as? HTTPURLResponse else {
            throw FizzyError.network(message: "Invalid response type", cause: nil)
        }
        try Self.checkSignedAnswer(response, sentTo: url)
        return DownloadResult(
            body: DownloadBody(buffered: data),
            contentType: response.value(forHTTPHeaderField: "Content-Type") ?? "",
            contentLength: Int64(data.count),
            filename: filename)
    }

    /// Hop 2's answer: a 2xx from the URL it was sent to is the file. A
    /// redirect, an answer from another URL (a redirect followed below the
    /// SDK) and any other status are api errors, never retryable, rendering
    /// at most an origin.
    static func checkSignedAnswer(_ response: HTTPURLResponse, sentTo url: URL) throws {
        let status = response.statusCode
        let requestId = response.value(forHTTPHeaderField: "X-Request-Id")
        if redirectStatuses.contains(status) {
            throw FizzyError.api(
                message: "redirect \(status) on the signed download hop is not followed",
                httpStatus: status, hint: nil, requestId: requestId, retryable: false)
        }
        if let answered = response.url, !isSameResource(answered, url) {
            throw FizzyError.api(
                message: "The signed download hop was answered from \(displayOrigin(answered)), not its URL: a redirect on it is not followed",
                httpStatus: status, hint: nil, requestId: requestId, retryable: false)
        }
        guard (200..<300).contains(status) else {
            throw FizzyError.api(
                message: "download failed with status \(status)", httpStatus: status, hint: nil,
                requestId: requestId, retryable: false)
        }
    }

    /// A hop-2 failure as the caller sees it: their cancellation as theirs; a
    /// stall or a timer's lapse as a retryable network timeout naming the
    /// phase; anything else as a retryable network error. Each names the
    /// target's origin alone.
    static func signedHopError(_ error: any Error, phase: StorageWatchdog.Phase, origin: String) -> any Error {
        if let stall = error as? StorageStall {
            return FizzyError.network(
                message: "The download from \(origin) stalled: no bytes moved for \(describe(stall.after)) while \(downloadPhase(stall.phase))",
                cause: URLError(.timedOut, userInfo: originInfo(origin)))
        }
        if Task.isCancelled || HTTPClient.isCancellation(error) { return CancellationError() }
        if (error as? URLError)?.code == .timedOut {
            return FizzyError.network(
                message: "The download from \(origin) timed out while \(downloadPhase(phase))",
                cause: projectedStorageError(error))
        }
        return FizzyError.network(
            message: "The download from \(origin) failed in transit", cause: projectedStorageError(error))
    }

    static func originInfo(_ origin: String) -> [String: Any] {
        guard let url = URL(string: origin) else { return [:] }
        return [NSURLErrorFailingURLErrorKey: url, NSURLErrorFailingURLStringErrorKey: origin]
    }

    /// A hop-2 phase as an error names it: a GET sends no file, and before the
    /// answer URLSession doesn't say whether it is still connecting.
    static func downloadPhase(_ phase: StorageWatchdog.Phase) -> String {
        switch phase {
        case .connecting: "connecting to the storage service or waiting for its answer"
        case .sending: "sending the request"
        case .awaiting: "waiting for the storage service to answer"
        case .receiving: "reading the file from the storage service"
        }
    }
}

// MARK: - Hop 1 on a client with no executor

extension HTTPClient {
    /// A download's hop 1 on a client with no executor
    /// (`UploadsService/download(_:)`): a GET with the auth strategy's
    /// credential and the request's headers (the `User-Agent` alone) and
    /// nothing else: no ETag cache, no `URLCache`, and no redirect followed,
    /// so a redirect comes back as the answer for the caller to dispatch on. Resent on a network error and on
    /// the policy's statuses (429, 502, 503, 504; never 500), honouring
    /// `Retry-After` at each (a wait no sleep can represent hands the answer
    /// back instead); a non-retryable `FizzyError` is never resent. A 2xx
    /// answered from another URL than the one sent (a transport of the app's
    /// that followed the redirect) is a usage error.
    /// `FizzyConfig/timeoutInterval` is the request's `timeoutInterval`:
    /// URLSession's idle timer, so it bounds the wait for the answer, and a
    /// direct 2xx's body only where it delivers no byte for that long. Hooks
    /// and errors render the URL as its origin alone.
    func performDownloadHop(
        _ request: ExecutorRequest, config: FizzyConfig, hooks: any FizzyHooks
    ) async throws -> (Data, HTTPURLResponse) {
        try refuseOffOrigin(request.url)
        let url = request.url
        try Self.requireSecureTransport(
            url, allowInsecure: config.allowInsecure, developmentHosts: config.developmentHTTPHosts)
        let display = Self.origin(of: url)
        let policy = request.retryPolicy
        let maxAttempts = max(policy.maxAttempts, 1)
        let options = RequestOptions.followingNoRedirect()

        for attempt in 1...maxAttempts {
            var outgoing = URLRequest(url: url)
            outgoing.httpMethod = "GET"
            outgoing.timeoutInterval = config.timeoutInterval
            outgoing.cachePolicy = .reloadIgnoringLocalCacheData
            // Outside the do/catch, as for any request: what the auth
            // strategy throws is its own, never resent.
            try await authenticate(&outgoing, skipAuth: false)
            for (name, value) in request.headers { outgoing.setValue(value, forHTTPHeaderField: name) }
            try Task.checkCancellation()

            let info = RequestInfo(method: "GET", url: display, attempt: attempt)
            hooks.onRequestStart(info)
            let startTime = CFAbsoluteTimeGetCurrent()
            func ended(_ status: Int) {
                let durationMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                hooks.onRequestEnd(info, result: RequestResult(statusCode: status, durationMs: durationMs))
            }

            let sent: Result<(Data, URLResponse), any Error>
            do {
                sent = .success(try await transport.data(for: outgoing, requestOptions: options))
            } catch {
                sent = .failure(error)
            }
            let failure: any Error
            var delay: TimeInterval?
            switch sent {
            case .success(let (data, response)):
                guard let http = response as? HTTPURLResponse else {
                    ended(0)
                    throw FizzyError.network(message: "Invalid response type", cause: nil)
                }
                ended(http.statusCode)
                let status = http.statusCode
                // The redirect-free policy rides only this SDK's own
                // transport: one of the app's (`data(for:)` alone, or a
                // wrapper) may follow hop 1's redirect, carrying the
                // credential to a same-origin Disk URL or answering with the
                // sign-in page as the file. A 2xx from another URL is that.
                if (200..<300).contains(status), let answered = http.url, !Self.isSameResource(answered, url) {
                    let landed = Self.origin(of: answered)
                    let from = landed == display ? "another URL on \(display)" : "\(landed), not \(display)"
                    throw FizzyError.usage(
                        message: "The transport followed the download's redirect (answered from \(from)); not read as the file",
                        hint: "A download needs a transport that hands every redirect back as its answer, as URLSessionTransport does for a download")
                }
                // A redirect, a 2xx, or a status no resend changes: the
                // caller's to read. A 500 is never resent.
                guard status != 500, policy.retryOn.contains(status), attempt < maxAttempts else {
                    return (data, http)
                }
                failure = FizzyError.fromHTTPResponse(
                    status: status, data: data, headers: http.allHeaderFields as? [String: String] ?? [:],
                    requestId: http.value(forHTTPHeaderField: "X-Request-Id"))
                delay = Self.downloadRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                // A wait no sleep can represent is not waited for: the
                // answer is handed back as the last one would be, before any
                // retry is announced.
                if let delay, Self.sleepNanoseconds(delay) == nil { return (data, http) }
            case .failure(let error):
                ended(0)
                if Self.isCancellation(error) || Task.isCancelled { throw CancellationError() }
                if let fizzyError = error as? FizzyError {
                    // The transport's own verdict: resent only when it says
                    // a resend can help, and, for one carrying a status,
                    // only at a status the policy resends (never 500), as a
                    // returned answer is.
                    let projected = UploadsService.downloadNeverResent500(Self.downloadProjected(fizzyError))
                    let resendable = projected.isRetryable
                        && (fizzyError.httpStatusCode.map { policy.retryOn.contains($0) && $0 != 500 } ?? true)
                    guard resendable, attempt < maxAttempts else { throw projected }
                    failure = projected
                } else {
                    let projected = Self.downloadNetworkError(error, origin: display)
                    guard attempt < maxAttempts else { throw projected }
                    failure = projected
                }
            }
            let seconds = delay ?? calculateDelay(
                attempt: attempt, baseDelayMs: policy.baseDelayMs, backoff: policy.backoff,
                retryAfterHeader: nil, statusCode: nil)
            hooks.onRetry(info, attempt: attempt, error: failure, delaySeconds: seconds)
            if let nanoseconds = Self.sleepNanoseconds(seconds), nanoseconds > 0 {
                try await Task.sleep(nanoseconds: nanoseconds)
            }
            try Task.checkCancellation()
        }
        throw FizzyError.network(message: "Download failed after \(maxAttempts) attempts", cause: nil)
    }

    /// A wait in seconds as `Task.sleep`'s nanoseconds, or nil when it is
    /// negative, not finite, or past what a `UInt64` holds (about 584
    /// years), where the conversion would trap.
    static func sleepNanoseconds(_ seconds: TimeInterval) -> UInt64? {
        let nanoseconds = seconds * 1_000_000_000
        guard nanoseconds.isFinite, nanoseconds >= 0, nanoseconds < Double(UInt64.max) else { return nil }
        return UInt64(nanoseconds)
    }

    /// Whether two URLs name the same resource: the same origin and the same
    /// percent-encoded path and query, byte for byte (hop 2's rule,
    /// `UploadsService.isSameResource`), but that an empty path is "/", as
    /// URLSession reports a URL sent with none.
    static func isSameResource(_ a: URL, _ b: URL) -> Bool {
        guard let ca = URLComponents(url: a, resolvingAgainstBaseURL: true),
              let cb = URLComponents(url: b, resolvingAgainstBaseURL: true)
        else { return false }
        func path(_ c: URLComponents) -> String { c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath }
        return origin(of: a) == origin(of: b)
            && path(ca) == path(cb)
            && ca.percentEncodedQuery == cb.percentEncodedQuery
    }

    /// `Retry-After` as seconds for a download's resend: an integer, 0
    /// included, or an HTTP date.
    static func downloadRetryAfter(_ value: String?) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = Int(value) { return seconds >= 0 ? TimeInterval(seconds) : nil }
        return FizzyError.parseRetryAfter(value).map(TimeInterval.init)
    }

    /// A download hop-1 transport failure as the SDK's network error: a
    /// timeout says so, and either names the origin alone, with a cause that
    /// keeps the failure's code and none of the URL past its origin.
    static func downloadNetworkError(_ error: any Error, origin: String) -> FizzyError {
        let timedOut = (error as? URLError)?.code == .timedOut
        return .network(
            message: timedOut ? "The download request to \(origin) timed out" : "The download request to \(origin) failed",
            cause: downloadProjectedCause(error))
    }

    /// A `FizzyError` a download's hop 1 met (the transport's own, or one it
    /// wrapped), with a `.network` cause projected to the URL's origin.
    static func downloadProjected(_ error: FizzyError) -> FizzyError {
        guard case .network(let message, let cause) = error else { return error }
        return .network(message: message, cause: cause.flatMap(downloadProjectedCause))
    }

    /// A failure as a download may carry it: a `URLError` keeps its code and
    /// its failing URL's origin alone; a `.network` its message with its
    /// cause projected; anything else only its domain and code, since its
    /// description is the transport's text.
    static func downloadProjectedCause(_ error: any Error) -> (any Error & Sendable)? {
        downloadProjectedCause(error, depth: 0)
    }

    /// `depth` bounds the chain as `projectedTransportError` does: one or two
    /// links in any real one, and a caller-built cycle ends.
    private static func downloadProjectedCause(_ error: any Error, depth: Int) -> (any Error & Sendable)? {
        if let urlError = error as? URLError {
            var userInfo: [String: Any] = [:]
            let failing = urlError.failingURL
                ?? (urlError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
            if let failing, let origin = URL(string: Self.origin(of: failing)) {
                userInfo[NSURLErrorFailingURLErrorKey] = origin
                userInfo[NSURLErrorFailingURLStringErrorKey] = origin.absoluteString
            }
            return URLError(urlError.code, userInfo: userInfo)
        }
        if let fizzyError = error as? FizzyError {
            guard case .network(let message, let cause) = fizzyError else { return fizzyError }
            guard let cause, depth < 8 else { return FizzyError.network(message: message, cause: nil) }
            return FizzyError.network(message: message, cause: downloadProjectedCause(cause, depth: depth + 1))
        }
        if error is CancellationError { return CancellationError() }
        let nsError = error as NSError
        return NSError(domain: nsError.domain, code: nsError.code)
    }
}

/// Hop 2 streamed over the SDK's own storage session: a data task whose
/// delegate refuses every redirect (the 3xx is the answer), hands the answer
/// back as soon as its headers come, and queues the body's chunks for the
/// caller's reads. The watchdog runs until the answer, then only while a read
/// waits for the network. A queue past `highWater` suspends the task until
/// reads bring it under `lowWater`, so a caller that reads slowly holds no
/// more than that in memory.
final class StreamingDownload: NSObject, URLSessionDataDelegate, DownloadSource, @unchecked Sendable {
    static let highWater = 4 << 20
    static let lowWater = 1 << 20

    private let watchdog: StorageWatchdog
    private let origin: String

    private let lock = NSLock()
    // Guarded by `lock`.
    private var task: URLSessionDataTask?
    private var answer: CheckedContinuation<HTTPURLResponse, any Error>?
    private var chunks: [Data] = []
    private var buffered = 0
    private var suspended = false
    /// How the transfer ended: nil while it runs.
    private var end: Result<Void, any Error>?
    private var reader: CheckedContinuation<Void, Never>?
    /// Whether a read is under way, from its first look at the buffer until it
    /// returns. One read runs at a time: a second would take the first's
    /// place as `reader`, which would then never be woken, or the chunk the
    /// first was woken for.
    private var reading = false
    private var closed = false

    /// Held across each suspend or resume of the task, so they reach
    /// URLSession in the order the buffer asked for them.
    private let flow = NSLock()
    /// Guarded by `flow`: whether the task was last told to suspend.
    private var taskSuspended = false

    init(watchdog: StorageWatchdog, origin: String) {
        self.watchdog = watchdog
        self.origin = origin
    }

    /// Starts the GET and returns its answer once the headers come.
    func start(session: URLSession, request: URLRequest) async throws -> HTTPURLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = self
                let begun = lock.withLock { () -> Bool in
                    if end != nil || closed { return false }
                    self.task = task
                    self.answer = continuation
                    return true
                }
                guard begun else {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                watchdog.start { [weak self] phase in
                    guard let self else { return }
                    self.fail(StorageStall(phase: phase, after: self.watchdog.limit(in: phase)))
                }
                task.resume()
            }
        } onCancel: {
            watchdog.cancelledByCaller()
            fail(CancellationError())
        }
    }

    /// Ends the transfer with `error`, once: a pending answer or read hears it.
    private func fail(_ error: any Error) {
        let (answer, reader, task) = lock.withLock {
            () -> (CheckedContinuation<HTTPURLResponse, any Error>?, CheckedContinuation<Void, Never>?, URLSessionDataTask?) in
            if end == nil { end = .failure(error) }
            defer { self.answer = nil; self.reader = nil }
            return (self.answer, self.reader, self.task)
        }
        watchdog.stop()
        answer?.resume(throwing: error)
        reader?.resume()
        task?.cancel()
    }

    func next() async throws -> Data? {
        if Task.isCancelled {
            close()
            throw CancellationError()
        }
        let (ended, busy) = lock.withLock { () -> (Bool, Bool) in
            if closed { return (true, false) }
            defer { reading = true }
            return (false, reading)
        }
        if ended { return nil }
        if busy {
            // Another read is under way; it keeps its place, and the watchdog
            // is left as that read set it.
            throw FizzyError.usage(
                message: "a download body takes one read at a time: another read is still waiting",
                hint: "Await each next() before calling it again, or read from one task."
            )
        }
        defer { lock.withLock { reading = false } }
        enum NextRead { case chunk(Data, flowChanged: Bool), done, failed(any Error), wait }
        while true {
            let step: NextRead = lock.withLock {
                if closed { return .done }
                if !chunks.isEmpty {
                    let chunk = chunks.removeFirst()
                    buffered -= chunk.count
                    var flowChanged = false
                    if suspended, buffered <= Self.lowWater {
                        suspended = false
                        flowChanged = true
                    }
                    return .chunk(chunk, flowChanged: flowChanged)
                }
                switch end {
                case .success?: return .done
                case .failure(let error)?: return .failed(error)
                case nil: return .wait
                }
            }
            switch step {
            case .chunk(let chunk, let flowChanged):
                if flowChanged { applyFlow() }
                return chunk
            case .done:
                return nil
            case .failed(let error):
                throw UploadsService.signedHopError(error, phase: .receiving, origin: origin)
            case .wait:
                // The clock runs while this read waits for the network, and
                // only then.
                watchdog.release()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let ready = lock.withLock { () -> Bool in
                            if !chunks.isEmpty || end != nil || closed { return true }
                            reader = continuation
                            return false
                        }
                        if ready { continuation.resume() }
                    }
                } onCancel: {
                    watchdog.cancelledByCaller()
                    fail(CancellationError())
                }
                watchdog.hold()
            }
        }
    }

    func close() {
        let (task, reader, answer) = lock.withLock {
            () -> (URLSessionDataTask?, CheckedContinuation<Void, Never>?, CheckedContinuation<HTTPURLResponse, any Error>?) in
            closed = true
            chunks = []
            buffered = 0
            let running = end == nil ? self.task : nil
            if end == nil { end = .failure(CancellationError()) }
            defer { self.reader = nil; self.answer = nil }
            return (running, self.reader, self.answer)
        }
        watchdog.stop()
        reader?.resume()
        answer?.resume(throwing: CancellationError())
        task?.cancel()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // The signed URL is the one destination the API named.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let answer = lock.withLock { () -> CheckedContinuation<HTTPURLResponse, any Error>? in
            defer { self.answer = nil }
            return end == nil ? self.answer : nil
        }
        guard let answer else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            fail(URLError(.badServerResponse))
            answer.resume(throwing: URLError(.badServerResponse))
            return
        }
        // From here the clock stops until the caller reads.
        watchdog.answered()
        watchdog.hold()
        completionHandler(.allow)
        answer.resume(returning: http)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        watchdog.progress()
        let (reader, flowChanged) = lock.withLock { () -> (CheckedContinuation<Void, Never>?, Bool) in
            guard end == nil, !closed else { return (nil, false) }
            chunks.append(data)
            buffered += data.count
            var flowChanged = false
            if !suspended, buffered >= Self.highWater {
                suspended = true
                flowChanged = true
            }
            defer { self.reader = nil }
            return (self.reader, flowChanged)
        }
        if flowChanged { applyFlow() }
        reader?.resume()
    }

    /// Brings the task to the state `suspended` asks for now. The delegate
    /// and a read each flip `suspended` under `lock` and then call this,
    /// which reads the flag afresh under `flow` and acts only on a change:
    /// a read that drains the buffer while the delegate's suspend is still
    /// on its way waits behind it and then resumes the task, rather than
    /// resuming a running task the late suspend then stops for good.
    private func applyFlow() {
        flow.withLock {
            let (wanted, task) = lock.withLock { () -> (Bool, URLSessionDataTask?) in
                (suspended, end == nil ? self.task : nil)
            }
            guard let task, wanted != taskSuspended else { return }
            taskSuspended = wanted
            if wanted { task.suspend() } else { task.resume() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (answer, reader) = lock.withLock {
            () -> (CheckedContinuation<HTTPURLResponse, any Error>?, CheckedContinuation<Void, Never>?) in
            if end == nil { end = error.map { .failure($0) } ?? .success(()) }
            defer { self.answer = nil; self.reader = nil }
            return (self.answer, self.reader)
        }
        watchdog.stop()
        answer?.resume(throwing: error ?? URLError(.badServerResponse))
        reader?.resume()
    }
}
