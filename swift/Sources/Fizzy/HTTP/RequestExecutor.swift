import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The seam above the SDK's retry, auth and cache loop.
///
/// Generated operations describe the request; the executor decides how to send
/// it. A client built with no executor sends through the SDK's own stack, which
/// is also public as `DefaultExecutor`. A client built with
/// `FizzyClient/init(executor:userAgent:config:hooks:)` hands every API
/// request to the app's executor and steps aside entirely: no auth, no retry,
/// no ETag cache, no redirect policy. Each call (each page of a walk) is
/// exactly one `execute(_:)`, whatever comes back.
///
/// Throw `ExecutorError/cacheMiss` for a cache-only read the executor cannot
/// answer, `ExecutorError/timedOut` when it gave up waiting, and let Swift's
/// own cancellation (`CancellationError`, `URLError(.cancelled)`) propagate.
/// Any other error reaches the caller as the executor threw it: the same
/// instance, not wrapped as `FizzyError/network(message:cause:)`, since an
/// app executor's failures are already in the app's vocabulary. A
/// `FizzyError` the executor throws (a wrapped `DefaultExecutor` does)
/// surfaces as it is.
public protocol RequestExecutor: Sendable {
    /// Sends one request and returns the final response, whatever its status.
    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse

    /// Whether this executor calls a body's `RequestBody/onProgress` as bytes
    /// go out. False unless the executor says otherwise; the SDK never depends
    /// on progress firing.
    var supportsUploadProgress: Bool { get }
}

extension RequestExecutor {
    public var supportsUploadProgress: Bool { false }
}

/// One API request, as the SDK built it.
public struct ExecutorRequest: Sendable {
    /// What the call is.
    public let operation: OperationInfo
    /// The method the SDK built. Never changed after this point.
    public let method: String
    /// Absolute, on the API origin (a walk's next page is same-origin).
    public let url: URL
    /// The complete header set: `User-Agent`, `Accept`, `Content-Type`
    /// when there is a body, on a GET the cache policy's `Cache-Control`
    /// (`CachePolicy`), and the caller's validated headers; for a
    /// `MagicLinkFlow` step, the flow's own `Cookie` (see `skipAuth`).
    /// Never `Authorization`: the executor authenticates. Set each one; never
    /// append to what your own stack adds.
    public let headers: [String: String]
    /// The body, if any. JSON bodies are `.data`.
    public let body: RequestBody?
    /// Whether resending after a lost answer is safe: the method is GET, HEAD,
    /// PUT or DELETE, or the behavior model marks the operation idempotent.
    public let idempotent: Bool
    /// The call's options, values untouched, save that on any method but GET
    /// the `CachePolicy/Key` value is `.default`. That key is how a caller
    /// asks for a cache-only or network-only read.
    public let requestOptions: RequestOptions
    /// Send this request without the client's authentication: no session
    /// credential, no token, no cookie but the one in `headers`.
    ///
    /// Set on every request a `MagicLinkFlow` sends, which is
    /// pre-authentication bootstrap: the only credential it carries is the
    /// flow's own `Cookie` (none when it starts; exactly the
    /// `pending_authentication_token` cookie when it redeems; the new
    /// session's cookie when it completes signup). False for every generated
    /// operation called normally.
    ///
    /// `DefaultExecutor` honours it: it runs no auth strategy on any attempt
    /// or redirect hop, keeps its cookie store and ETag cache out of the
    /// request, and sends the request's own `Cookie` as given, with every
    /// other protection unchanged (origin and credential refusals, retry
    /// policy, redirect guards, hooks). An app executor that does its own
    /// authentication should honour it the same way: send no session
    /// credentials of its own, only the headers given.
    public let skipAuth: Bool
    /// The operation's retry policy, read-only: what the default executor would
    /// do with this request (`maxAttempts` is 1 when a resend is not safe, for
    /// a walk's follow-up page, which the default stack sends once, and when
    /// the client's `enableRetry` is off). The SDK never retries under an app
    /// executor; an executor that wants the SDK's retry behaviour honours this.
    /// `DefaultExecutor` honours the whole of it, except that it never sends a
    /// request that is not `idempotent` more than once, whatever policy a
    /// wrapper set here.
    public var retryPolicy: RetryConfig

    /// Which of the default stack's entry points this request is, so a
    /// wrapped `DefaultExecutor` sends it exactly as an unwrapped client would.
    package let kind: Kind

    package enum Kind: Sendable {
        /// An operation's request (or a page read), under its retry configuration.
        case operation(retryConfig: RetryConfig?)
        /// A walk's follow-up page: one send, no retry, as before the seam.
        case page
    }

    /// Whether this is a download's hop 1 (`UploadsService/download(_:)`), by
    /// what it says it is, so a request a wrapper rebuilt is one too. No
    /// generated operation is named so. `DefaultExecutor` refuses it.
    package var isDownloadHop: Bool {
        operation.operation == "UploadsDownload" && method.uppercased() == "GET"
    }

    /// A request for an executor. With no `retryPolicy`, the one the default
    /// stack gives the operation: its behavior-model retry, capped at one
    /// attempt when the request is not idempotent.
    public init(
        operation: OperationInfo,
        method: String,
        url: URL,
        headers: [String: String] = [:],
        body: RequestBody? = nil,
        idempotent: Bool,
        requestOptions: RequestOptions = .init(),
        retryPolicy: RetryConfig? = nil,
        skipAuth: Bool = false
    ) {
        self.init(
            operation: operation, method: method, url: url, headers: headers, body: body,
            idempotent: idempotent, requestOptions: requestOptions,
            kind: .operation(retryConfig: retryPolicy ?? Metadata.retryConfig(for: operation.operation)),
            skipAuth: skipAuth)
    }

    package init(
        operation: OperationInfo,
        method: String,
        url: URL,
        headers: [String: String],
        body: RequestBody?,
        idempotent: Bool,
        requestOptions: RequestOptions,
        kind: Kind,
        skipAuth: Bool = false
    ) {
        self.operation = operation
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.idempotent = idempotent
        self.requestOptions = requestOptions
        self.kind = kind
        self.skipAuth = skipAuth
        self.retryPolicy = Self.retryPolicy(kind: kind, idempotent: idempotent)
    }

    /// A copy with `name` set to `value` over any same-named header.
    package func settingHeader(_ name: String, _ value: String) -> ExecutorRequest {
        var headers = self.headers.filter { $0.key.caseInsensitiveCompare(name) != .orderedSame }
        headers[name] = value
        return copy(headers: headers, skipAuth: skipAuth)
    }

    /// A copy marked `skipAuth`, everything else as it was.
    package func skippingAuth() -> ExecutorRequest {
        copy(headers: headers, skipAuth: true)
    }

    private func copy(headers: [String: String], skipAuth: Bool) -> ExecutorRequest {
        var copy = ExecutorRequest(
            operation: operation, method: method, url: url, headers: headers, body: body,
            idempotent: idempotent, requestOptions: requestOptions, kind: kind, skipAuth: skipAuth)
        copy.retryPolicy = retryPolicy
        return copy
    }

    /// The policy the default stack applies to a request of this kind.
    static func retryPolicy(kind: Kind, idempotent: Bool) -> RetryConfig {
        let base: RetryConfig
        switch kind {
        case .operation(let config): base = config ?? .default
        case .page: base = RetryConfig(
            maxAttempts: 1, baseDelayMs: RetryConfig.default.baseDelayMs,
            backoff: RetryConfig.default.backoff, retryOn: [])
        }
        guard idempotent else {
            return RetryConfig(maxAttempts: 1, baseDelayMs: base.baseDelayMs, backoff: base.backoff, retryOn: base.retryOn)
        }
        return base
    }

    /// The value of a header, its name compared case-insensitively.
    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// The final response an executor got.
public struct ExecutorResponse: Sendable {
    /// The final response's status, 200 to 599: a 1xx is an interim response
    /// the HTTP stack consumes, and anything else is refused with
    /// `FizzyError.usage`.
    public let status: Int
    /// Response headers.
    public let headers: [String: String]
    /// The whole response body.
    public let body: Data
    /// Where the final response came from, when the executor followed a
    /// redirect. A walk resolves its next link against this.
    public let url: URL?
    /// The executor's cache revalidated a stored response: it sent
    /// validators, the origin answered *this* request 304, and this is the
    /// stored 200 (basecamp-sdk SPEC §13 "Revalidated responses"). Not for a
    /// response the cache served as fresh without asking the origin, nor a
    /// cache-only answer: set wrongly, it hides a change. Read only on a GET
    /// answered 2xx, where `FizzyClient/observe(requestOptions:_:)` counts it
    /// as the store's 304 and `onRequestEnd` reports it as `fromCache`. False
    /// by default, which costs only a redraw.
    public let notModified: Bool

    public init(
        status: Int, headers: [String: String] = [:], body: Data = Data(), url: URL? = nil,
        notModified: Bool = false
    ) {
        self.status = status
        self.headers = headers
        self.body = body
        self.url = url
        self.notModified = notModified
    }
}

/// The typed outcomes an executor reports instead of a response.
public enum ExecutorError: Error, Sendable, Equatable {
    /// A cache-only read the executor cannot answer. Surfaces as
    /// `FizzyError/cacheMiss(message:httpStatus:)`, not retryable.
    case cacheMiss
    /// The executor gave up waiting. Surfaces as a retryable
    /// `FizzyError/network(message:cause:)`; the SDK never resends.
    case timedOut
}

/// A request body: bytes, a file, or a stream the sender opens. A file or
/// stream body is never read into memory by the SDK's default stack.
public struct RequestBody: Sendable {
    /// Where the bytes come from.
    public enum Source: Sendable {
        case data(Data)
        case file(URL)
        /// Opened once per send: a retry calls it again, so it must return a
        /// fresh stream each time.
        case stream(open: @Sendable () throws -> InputStream)
    }

    /// The body's media type, sent as `Content-Type`.
    public let contentType: String
    /// Bytes, when known. Sent as `Content-Length` for a file or stream.
    public let length: Int64?
    /// Where the bytes come from.
    public let source: Source
    /// Upload progress, reported by whoever sends the body: `sent` bytes so
    /// far of `total` (the length, when known). The default stack does not
    /// report it (`DefaultExecutor/supportsUploadProgress` is false).
    public let onProgress: (@Sendable (_ sent: Int64, _ total: Int64?) -> Void)?

    public init(
        contentType: String,
        length: Int64?,
        source: Source,
        onProgress: (@Sendable (_ sent: Int64, _ total: Int64?) -> Void)? = nil
    ) {
        self.contentType = contentType
        self.length = length
        self.source = source
        self.onProgress = onProgress
    }

    /// A body held in memory.
    public static func data(
        _ data: Data, contentType: String,
        onProgress: (@Sendable (_ sent: Int64, _ total: Int64?) -> Void)? = nil
    ) -> RequestBody {
        RequestBody(contentType: contentType, length: Int64(data.count), source: .data(data), onProgress: onProgress)
    }

    /// A body read from a local file as it is sent. The length is the file's
    /// size, read now; nil when the file cannot be inspected.
    public static func file(
        _ url: URL, contentType: String,
        onProgress: (@Sendable (_ sent: Int64, _ total: Int64?) -> Void)? = nil
    ) -> RequestBody {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        return RequestBody(contentType: contentType, length: size, source: .file(url), onProgress: onProgress)
    }

    /// A body read from a stream as it is sent. `open` is called once per
    /// send and must return a fresh stream positioned at the start.
    public static func stream(
        contentType: String, length: Int64?,
        onProgress: (@Sendable (_ sent: Int64, _ total: Int64?) -> Void)? = nil,
        open: @escaping @Sendable () throws -> InputStream
    ) -> RequestBody {
        RequestBody(contentType: contentType, length: length, source: .stream(open: open), onProgress: onProgress)
    }

    /// A fresh stream over the body, for an executor that sends streams.
    public func makeStream() throws -> InputStream {
        switch source {
        case .data(let data):
            return InputStream(data: data)
        case .file(let url):
            guard let stream = InputStream(url: url) else {
                throw FizzyError.usage(message: "Cannot open upload file: \(url.lastPathComponent)", hint: nil)
            }
            return stream
        case .stream(let open):
            return try open()
        }
    }

    /// The whole body in memory, for an executor whose HTTP stack takes only
    /// bytes. Reads a file or stream to its end.
    public func readAll() throws -> Data {
        if case .data(let data) = source { return data }
        let stream = try makeStream()
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n < 0 { throw stream.streamError ?? FizzyError.usage(message: "Upload stream failed", hint: nil) }
            if n == 0 { break }
            out.append(buffer, count: n)
        }
        return out
    }
}

/// The SDK's own request stack as a `RequestExecutor`: auth injection, retry,
/// the ETag cache, caller headers and `configure`, and the `Transport`
/// beneath it. A client built without an executor already sends through
/// exactly this stack; construct one to wrap it (to log, or to route some
/// operations to your own runtime) and hand the wrapper to
/// `FizzyClient/init(executor:userAgent:config:hooks:)`.
///
/// It authenticates only requests on `FizzyConfig/baseURL`'s origin, or on
/// loopback (for local servers and the shipped conformance suite); a request
/// for any other origin is `FizzyError/usage(message:hint:)` before a
/// credential is fetched. It sends plain HTTP only to localhost and to its own
/// configuration's `FizzyConfig/developmentHTTPHosts` (or with
/// `FizzyConfig/allowInsecure`): a client listing a host does not lend it to
/// an executor built without it. Its ETag cache steps aside for a request whose
/// headers carry `Authorization`, `Cookie`, `If-None-Match` or
/// `If-Modified-Since`.
///
/// A request marked `ExecutorRequest/skipAuth` (every `MagicLinkFlow` step)
/// goes without the auth strategy on every attempt and redirect hop, and
/// without the cookie store and the ETag cache: its own `Cookie`, if any,
/// is the only credential sent.
///
/// It sends no downloads: `UploadsService/download(_:)` on a client built on
/// it, or on a wrapper that hands it the download's request, is
/// `FizzyError/usage(message:hint:)` before anything is sent. A client with no
/// executor downloads, and so does an executor of your own that sends the
/// `UploadsDownload` operation itself.
///
/// With its ETag cache on, a GET under `CachePolicy.cacheOnly` is answered
/// from the cache, or throws `ExecutorError.cacheMiss`, sending nothing.
/// Without it, a cache-only read (`Cache-Control: only-if-cached`) the origin answers
/// with a 504 comes back as that response, status, headers, body and final
/// URL, never retried; a client maps it to `FizzyError/cacheMiss(message:httpStatus:)`.
///
/// A client on a wrapped default executor treats it as an app executor: it
/// fires request hooks once per `execute` and refuses `configure`. Pass
/// `hooks` here to also observe the default stack's own attempts and retries.
/// A response its ETag cache answered with a 304 comes back with
/// `ExecutorResponse/notModified` set, so a wrapper that returns it
/// unchanged reports the revalidation; one that builds its own response
/// decides the flag for itself. A redirected 304, which the cache never
/// answers, and a cache-only answer, which asked no one, are not flagged.
public final class DefaultExecutor: RequestExecutor {
    package let httpClient: HTTPClient

    /// A default executor with a static access token.
    public convenience init(
        accessToken: String,
        userAgent: String,
        config: FizzyConfig = FizzyConfig(),
        hooks: (any FizzyHooks)? = nil,
        transport: (any Transport)? = nil
    ) {
        self.init(
            auth: BearerAuth(tokenProvider: StaticTokenProvider(accessToken)),
            userAgent: userAgent, config: config, hooks: hooks, transport: transport)
    }

    /// A default executor with a token provider.
    public convenience init(
        tokenProvider: any TokenProvider,
        userAgent: String,
        config: FizzyConfig = FizzyConfig(),
        hooks: (any FizzyHooks)? = nil,
        transport: (any Transport)? = nil
    ) {
        self.init(
            auth: BearerAuth(tokenProvider: tokenProvider),
            userAgent: userAgent, config: config, hooks: hooks, transport: transport)
    }

    /// A default executor with any authentication strategy.
    public init(
        auth: any AuthStrategy,
        userAgent: String,
        config: FizzyConfig = FizzyConfig(),
        hooks: (any FizzyHooks)? = nil,
        transport: (any Transport)? = nil
    ) {
        self.httpClient = HTTPClient(
            transport: transport ?? URLSessionTransport(),
            authStrategy: AppAuthStrategy(inner: auth),
            config: config.withUserAgent(userAgent),
            hooks: hooks ?? NoopHooks(),
            cache: config.enableCache ? ETagCache() : nil
        )
    }

    public func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        // Refused rather than sent as an API GET, which would follow a
        // same-origin redirect to the Disk service with the credential on.
        if request.isDownloadHop {
            throw FizzyError.usage(
                message: "The default executor sends no downloads",
                hint: "Download on a client with no executor, or send the UploadsDownload operation from an executor of your own")
        }
        let answer: HTTPClient.Answer
        do {
            // The origin's own answer to only-if-cached (a 504) comes back as
            // the response it was, status, headers, body and final URL. The
            // client that built the request classifies it from that request;
            // a wrapper that rewrote Cache-Control owns the classification.
            // Whether the store answered it with a 304 is this execute's own
            // outcome, carried as a value: nothing the auth strategy or a
            // client inside it awaits can set or clear it.
            answer = try await httpClient.perform(request, cacheMissResponse: true)
        } catch let failure as AppAuthStrategy.Failure {
            // The app's auth strategy is the app's code: what it threw leaves
            // as it was thrown, as it does from a client with no executor.
            throw failure.error
        } catch {
            throw Self.typedOutcome(error)
        }
        var headers: [String: String] = [:]
        let response = answer.response
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String { headers[key] = value }
        }
        return ExecutorResponse(
            status: response.statusCode, headers: headers, body: answer.data, url: response.url,
            notModified: answer.notModified)
    }

    /// The typed executor outcomes: the default stack's cache miss and timeout
    /// leave `execute` as `ExecutorError.cacheMiss` and
    /// `ExecutorError.timedOut`, as any executor's would. Cancellation, an
    /// `ExecutorError` and a `FizzyError` pass through; anything else (a
    /// follow-up page's raw transport error) is `network`, its cause projected.
    static func typedOutcome(_ error: any Error) -> any Error {
        if case .cacheMiss? = error as? FizzyError { return ExecutorError.cacheMiss }
        if isTimeout(error) { return ExecutorError.timedOut }
        if error is ExecutorError || error is FizzyError || HTTPClient.isCancellation(error) { return error }
        return FizzyError.network(message: "Network error", cause: HTTPClient.projectedTransportError(error))
    }

    private static func isTimeout(_ error: any Error) -> Bool {
        if (error as? URLError)?.code == .timedOut { return true }
        if case .network(_, let cause?)? = error as? FizzyError { return isTimeout(cause) }
        return false
    }
}

/// The app's auth strategy as `DefaultExecutor` runs it. What it throws is
/// the app's own error, not a failure to send, so it is marked on its way out
/// of the stack and leaves `execute` unchanged rather than as `network`. A
/// `FizzyError` and cancellation keep their own meaning, unmarked.
struct AppAuthStrategy: AuthStrategy {
    struct Failure: Error, @unchecked Sendable {
        let error: any Error
    }

    let inner: any AuthStrategy

    func authenticate(_ request: inout URLRequest) async throws {
        do {
            try await inner.authenticate(&request)
        } catch let error where error is FizzyError || HTTPClient.isCancellation(error) {
            throw error
        } catch {
            throw Failure(error: error)
        }
    }
}

/// The auth strategy of a client built on an app executor: it never sends an
/// authenticated request itself, so reaching this is a bug, and fails loudly.
struct ExecutorOwnsAuth: AuthStrategy {
    func authenticate(_ request: inout URLRequest) async throws {
        throw FizzyError.usage(
            message: "This client sends API requests through its RequestExecutor, which authenticates them",
            hint: nil)
    }
}

/// The transport of a client built on an app executor: never reached, since
/// every request goes to the executor.
package struct ExecutorOwnsTransport: Transport {
    package init() {}

    package func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw FizzyError.usage(
            message: "This client sends API requests through its RequestExecutor",
            hint: nil)
    }
}
