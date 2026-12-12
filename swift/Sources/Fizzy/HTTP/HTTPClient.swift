import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import CoreFoundation
import Crypto

/// Internal HTTP client that wraps a `Transport` with authentication,
/// retry with exponential backoff, ETag caching, and hooks lifecycle.
///
/// This is the workhorse of the SDK. It handles the full request lifecycle:
/// 1. Token injection (auth strategy + User-Agent)
/// 2. Hooks notifications (request start/end)
/// 3. ETag cache check/store
/// 4. Retry with exponential backoff + jitter on 429/503
package final class HTTPClient: Sendable {
    private let transport: any Transport
    private let authStrategy: any AuthStrategy
    private let config: FizzyConfig
    private let hooks: any FizzyHooks
    private let cache: ETagCache?
    /// The app's executor, when the client was built on one: every API
    /// request goes there, and this stack steps aside.
    package let appExecutor: (any RequestExecutor)?
    /// The transport an upload's storage hop rides: the one named at
    /// construction, else the API transport's `Transport/storageTransport`.
    /// Never the API transport itself, the auth strategy or an app executor.
    /// Read when an upload sends, not at construction: a
    /// `URLSessionTransport(session:)` builds its storage session on first
    /// read, so a client that never uploads builds none.
    package var storageTransport: any Transport {
        namedStorageTransport ?? transport.storageTransport
    }
    private let namedStorageTransport: (any Transport)?
    /// The storage hop's stall bound: `StorageBounds/stall` unless the
    /// conformance runner or a test shortened it.
    package var storageStallLimit: TimeInterval { storageStall.value }
    private let storageStall = StorageStallOverride()

    /// Shortens this client's storage stall bound, for the conformance runner
    /// (`FizzyClient/setStorageStallTimeoutForConformance(_:)`) and tests:
    /// never configuration.
    package func overrideStorageStall(_ seconds: TimeInterval) {
        guard seconds > 0 else { return }
        storageStall.value = seconds
    }

    /// A download's hop 1 (`UploadsService/download(_:)`): the client's
    /// attempts and backoff, resent on 429, 502, 503 and 504 and network
    /// errors. Never on 500: a server error is not resent.
    package static let downloadRetryPolicy = RetryConfig(
        maxAttempts: RetryConfig.default.maxAttempts, baseDelayMs: RetryConfig.default.baseDelayMs,
        backoff: RetryConfig.default.backoff, retryOn: [429, 502, 503, 504])

    private static let maxJitterMs: UInt64 = 100
    private static let defaultBaseDelayMs: UInt64 = 1_000
    /// Headers that describe a cached body and are replayed on a 304 that
    /// omits them: a page's continuation and its total count.
    private static let cachedBodyHeaders = ["Link", "X-Total-Count"]

    package init(
        transport: any Transport,
        authStrategy: any AuthStrategy,
        config: FizzyConfig,
        hooks: any FizzyHooks,
        cache: ETagCache?,
        appExecutor: (any RequestExecutor)? = nil,
        storageTransport: (any Transport)? = nil
    ) {
        self.namedStorageTransport = storageTransport
        self.transport = transport
        self.authStrategy = authStrategy
        self.config = config
        self.hooks = hooks
        self.cache = cache
        self.appExecutor = appExecutor
    }

    // MARK: - The executor seam

    /// Methods whose resend after a lost answer is safe.
    static let idempotentMethods: Set<String> = ["GET", "HEAD", "PUT", "DELETE"]

    /// Builds the `ExecutorRequest` for one request of a call: the SDK's
    /// descriptive headers and the caller's validated ones, never
    /// `Authorization`. Refused caller headers are a usage error here, before
    /// anything is sent.
    package func makeRequest(
        _ operation: OperationInfo,
        method: String,
        url: String,
        body: RequestBody? = nil,
        idempotent: Bool,
        requestOptions: RequestOptions,
        kind: ExecutorRequest.Kind
    ) throws -> ExecutorRequest {
        try requestOptions.validate()
        guard let requestURL = URL(string: url) else {
            if case .page = kind { throw FizzyError.usage(message: "Invalid pagination URL: \(url)", hint: nil) }
            // A download URL's path and query can be a capability: none of it.
            if case .download = kind { throw FizzyError.usage(message: "Invalid download URL", hint: nil) }
            throw FizzyError.usage(message: "Invalid URL: \(url)", hint: nil)
        }
        if case .download = kind {
            // A download's hop 1 is not a JSON request: the User-Agent alone,
            // no cache directive, no caller headers (it takes no options).
            var request = ExecutorRequest(
                operation: operation, method: "GET", url: requestURL, headers: ["User-Agent": config.userAgent],
                body: nil, idempotent: true, requestOptions: RequestOptions(), kind: .download)
            if !config.enableRetry {
                let policy = request.retryPolicy
                request.retryPolicy = RetryConfig(
                    maxAttempts: 1, baseDelayMs: policy.baseDelayMs, backoff: policy.backoff, retryOn: policy.retryOn)
            }
            return request
        }
        var headers: [String: String] = ["User-Agent": config.userAgent, "Accept": "application/json"]
        if let body { headers["Content-Type"] = body.contentType }
        // The cache policy's directive (basecamp-sdk SPEC §13 "Order on each
        // request"): after the SDK's descriptive headers, before the caller's,
        // so a caller Cache-Control replaces it.
        if method.uppercased() == "GET", let directive = requestOptions[CachePolicy.Key.self]?.directive {
            headers["Cache-Control"] = directive
        }
        for (name, value) in requestOptions.headers {
            // Owned names were refused above, so only Cache-Control can
            // collide with the SDK's; one entry per name, whatever its case.
            if let existing = headers.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                headers[existing] = nil
            }
            headers[name] = value
        }
        // The cache policy is a GET's (basecamp-sdk SPEC §13 "Cache Policy and
        // Reactive Reads"): on any other method it reaches the executor as
        // default, so a write called with cacheOnly is sent, not refused as a
        // miss.
        var options = requestOptions
        if method.uppercased() != "GET", let policy = options[CachePolicy.Key.self], policy != .default {
            options = options.with(CachePolicy.Key.self, .default)
        }
        var request = ExecutorRequest(
            operation: operation, method: method, url: requestURL, headers: headers, body: body,
            idempotent: Self.idempotentMethods.contains(method.uppercased()) || idempotent,
            requestOptions: options, kind: kind)
        // The client's retry switch: with retries off, the policy handed to an
        // executor allows one attempt.
        if !config.enableRetry {
            let policy = request.retryPolicy
            request.retryPolicy = RetryConfig(
                maxAttempts: 1, baseDelayMs: policy.baseDelayMs, backoff: policy.backoff, retryOn: policy.retryOn)
        }
        return request
    }

    /// Whether the client holds an ETag store: the cache is on and no app
    /// executor owns caching. `observe` runs its cache pass only then, or
    /// under an app executor.
    var hasStore: Bool { cache != nil }

    /// Sends a request through the client's executor: the app's, when the
    /// client was built on one, and otherwise the default stack.
    ///
    /// Every GET counts toward an observe pass (basecamp-sdk SPEC §13
    /// "Reactive reads"), recorded here and only here, once per call, from
    /// how it ended: a revalidation only when the call returned an answer the
    /// ETag store gave a 304, or an app executor's 2xx flagged
    /// `ExecutorResponse/notModified`; anything else — a fresh answer, a
    /// cache-only answer, a throw at any point — is not one. The pass's log is
    /// not handed down: whatever the call awaits beneath (an auth strategy, a
    /// transport, hooks, an app executor, and any client inside them) records
    /// into no pass, so another client's 304 never stands in for this call's.
    package func send(_ request: ExecutorRequest) async throws -> (Data, HTTPURLResponse) {
        let isGET = request.method.uppercased() == "GET"
        let answer: Answer
        do {
            answer = try await Revalidation.$current.withValue(nil) {
                if let appExecutor { return try await executeOnApp(appExecutor, request) }
                return try await perform(request)
            }
        } catch {
            if isGET { Revalidation.record(notModified: false) }
            throw error
        }
        if isGET { Revalidation.record(notModified: answer.notModified) }
        return (answer.data, answer.response)
    }

    /// One call's answer from the default stack or an app executor, and
    /// whether it was a revalidation: a 304 the ETag store answered with its
    /// stored 200, or an app executor's 2xx to a GET flagged
    /// `ExecutorResponse/notModified` (basecamp-sdk SPEC §13 "Revalidated
    /// responses"). Carried as a value, so nothing but the call's own outcome
    /// decides it.
    package struct Answer {
        package let data: Data
        package let response: HTTPURLResponse
        package let notModified: Bool

        init(_ data: Data, _ response: HTTPURLResponse, notModified: Bool = false) {
            self.data = data
            self.response = response
            self.notModified = notModified
        }

        init(_ answer: (Data, HTTPURLResponse), notModified: Bool = false) {
            self.init(answer.0, answer.1, notModified: notModified)
        }
    }

    /// The default stack for one `ExecutorRequest`: the entry point its kind
    /// names, with its headers and body as given. This is what
    /// `DefaultExecutor/execute(_:)` runs, and what a client with no executor
    /// runs.
    ///
    /// - Parameter cacheMissResponse: return the origin's 504 to a cache-only
    ///   read as the response it was (status, headers, body, final URL)
    ///   rather than throw `cacheMiss`. Still never retried. Set by
    ///   `DefaultExecutor`, whose caller maps that 504 as any executor's.
    package func perform(
        _ request: ExecutorRequest, cacheMissResponse: Bool = false
    ) async throws -> Answer {
        try refuseOffOrigin(request.url)
        let url = request.url.absoluteString
        switch request.kind {
        case .download:
            return try await performDownloadHop(request)
        case .page:
            return try await fetchPageAnswer(
                url: url, requestOptions: request.requestOptions, headers: request.headers,
                cacheMissResponse: cacheMissResponse, skipAuth: request.skipAuth)
        case .operation:
            var bodyData: Data?
            var streamBody: RequestBody?
            if let body = request.body {
                if case .data(let data) = body.source { bodyData = data } else { streamBody = body }
            }
            // `retryPolicy` is public and mutable: a wrapper may hand over any
            // policy. A request that is not safe to resend is sent once
            // whatever it says, as the initializer's cap would have it.
            let policy = request.idempotent ? request.retryPolicy : RetryConfig(
                maxAttempts: 1, baseDelayMs: request.retryPolicy.baseDelayMs,
                backoff: request.retryPolicy.backoff, retryOn: request.retryPolicy.retryOn)
            return try await performRequestAnswer(
                method: request.method, url: url, body: bodyData, contentType: request.body?.contentType,
                retryConfig: policy, requestOptions: request.requestOptions,
                headers: request.headers, streamBody: streamBody, cacheMissResponse: cacheMissResponse,
                skipAuth: request.skipAuth)
        }
    }

    /// One `execute` on the app's executor: no auth, no retry, no cache, no
    /// redirect policy. Request hooks fire once around it, with attempt 1;
    /// `onRetry` never does.
    private func executeOnApp(
        _ executor: any RequestExecutor, _ request: ExecutorRequest
    ) async throws -> Answer {
        if request.requestOptions.configure != nil {
            throw FizzyError.usage(
                message: "RequestOptions.configure is not supported with a RequestExecutor",
                hint: "configure mutates the default stack's URLRequest, which an app executor never builds; set headers or values instead")
        }
        // A download's URL can be a capability: hooks see its origin alone.
        let hookURL: String = if case .download = request.kind {
            Self.origin(of: request.url)
        } else {
            request.url.absoluteString
        }
        let info = RequestInfo(method: request.method, url: hookURL, attempt: 1)
        safeInvokeHooks { $0.onRequestStart(info) }
        let startTime = CFAbsoluteTimeGetCurrent()

        let response: ExecutorResponse
        do {
            // What observe counts is the response the executor returns, flag
            // and all (below), never what a nested client or a wrapped
            // DefaultExecutor's store saw beneath it: `send` hands no log down.
            response = try await executor.execute(request)
        } catch {
            let durationMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
            safeInvokeHooks { $0.onRequestEnd(info, result: RequestResult(statusCode: 0, durationMs: durationMs)) }
            // A cache-only GET whose directive a caller Cache-Control
            // replaced still asked for a cache-only read.
            throw Self.mapExecutorError(
                error,
                onlyIfCached: FizzyError.carriesOnlyIfCached(request.headers)
                    || (request.method.uppercased() == "GET" && request.requestOptions[CachePolicy.Key.self] == .cacheOnly))
        }
        let durationMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
        // basecamp-sdk SPEC §13 "Revalidated responses": the flag counts only
        // on a GET answered 2xx. A returned 304 is still api_error whatever it
        // says.
        let isGET = request.method.uppercased() == "GET"
        let revalidated = isGET && (200...299).contains(response.status) && response.notModified
        safeInvokeHooks {
            $0.onRequestEnd(info, result: RequestResult(
                statusCode: response.status, durationMs: durationMs, fromCache: revalidated))
        }
        // A 1xx is an interim response the executor's HTTP stack should have
        // consumed, and a number outside 100 to 599 is no status at all.
        // Either is a defect in the executor, refused before anything maps it.
        guard (200...599).contains(response.status) else {
            throw FizzyError.usage(
                message: "The RequestExecutor returned status \(response.status); an executor returns the final response's status, 200 to 599",
                hint: "A 1xx is an interim response the executor's HTTP stack must consume before returning")
        }
        guard let httpResponse = HTTPURLResponse(
            url: response.url ?? request.url, statusCode: response.status,
            httpVersion: "HTTP/1.1", headerFields: response.headers)
        else {
            throw FizzyError.network(message: "Invalid response type", cause: nil)
        }
        return Answer(response.body, httpResponse, notModified: revalidated)
    }

    /// The executor outcomes the SDK acts on: cancellation propagates as
    /// `CancellationError`, `ExecutorError.cacheMiss` (and URLSession's
    /// `cannotLoadFromNetwork` on an only-if-cached request) is `cacheMiss`,
    /// and `ExecutorError.timedOut` is a retryable `network`. Anything else
    /// is the executor's own error and reaches the caller as it was thrown:
    /// the same instance, not wrapped, copied or projected.
    static func mapExecutorError(_ error: any Error, onlyIfCached: Bool) -> any Error {
        if isCancellation(error) { return CancellationError() }
        if onlyIfCached, isCacheLoadRefusal(error) {
            return FizzyError.cacheMiss(message: FizzyError.cacheMissMessage(httpStatus: nil), httpStatus: nil)
        }
        if let executorError = error as? ExecutorError {
            switch executorError {
            case .cacheMiss:
                return FizzyError.cacheMiss(message: FizzyError.cacheMissMessage(httpStatus: nil), httpStatus: nil)
            case .timedOut:
                return FizzyError.network(message: "Request timed out", cause: ExecutorError.timedOut)
            }
        }
        return error
    }

    /// Headers that name who is asking or what the caller already holds:
    /// none of them is the SDK's on a request the ETag cache answers.
    static let identityAndValidatorHeaders: Set<String> = ["authorization", "cookie", "if-none-match", "if-modified-since"]

    /// Whether an executor request's headers carry one of those, its name
    /// compared case-insensitively.
    static func carriesIdentityOrValidator(_ headers: [String: String]?) -> Bool {
        headers?.keys.contains { identityAndValidatorHeaders.contains($0.lowercased()) } ?? false
    }

    /// Whether a response came from the URL requested without any redirect:
    /// no hop followed (`witness`, marked by `URLSessionTransport`), so a
    /// chain that ends back at the URL requested (A -> B -> A) still counts as
    /// redirected; and, for a transport that marks nothing, a final URL with
    /// the request's origin, path and query. A response naming no URL (a
    /// custom transport's) is taken as unredirected.
    static func isUnredirected(_ response: HTTPURLResponse, requestURL: URL, witness: RequestOptions.RedirectWitness?) -> Bool {
        if witness?.followed == true { return false }
        guard let final = response.url else { return true }
        guard let a = URLComponents(url: final, resolvingAgainstBaseURL: true),
              let b = URLComponents(url: requestURL, resolvingAgainstBaseURL: true) else { return false }
        return isSameOrigin(final.absoluteString, requestURL.absoluteString)
            && a.percentEncodedPath == b.percentEncodedPath
            && a.percentEncodedQuery == b.percentEncodedQuery
    }

    /// The ETag cache's key for a read (basecamp-sdk SPEC §17 "Cache Key"):
    /// the URL and a hash of every credential the SDK sees on the request when
    /// it builds it, each by name and value: `Authorization`, `Cookie`
    /// (CookieAuth's session) and any other header the client's auth strategy
    /// set (`authHeaderNames`, recorded by `authenticate`). A credential
    /// added below the SDK (a URLSession or transport layer, or an executor
    /// wrapper setting a header the strategy never set) is outside the key. Two
    /// identities reading one URL never share an entry, so one never sends
    /// the other's validator or is answered with its body, and a bearer
    /// identity and a cookie identity never collide even on equal values. The
    /// URL already names the account. No credential leaves the key as the URL.
    static func cacheKey(url: String, credentialsOf request: URLRequest, authHeaderNames: Set<String>) -> String {
        let names = authHeaderNames.union(["authorization", "cookie"]).sorted()
        let credentials = names.compactMap { name in
            request.value(forHTTPHeaderField: name).map { name + ":" + $0 }
        }
        guard !credentials.isEmpty else { return url }
        let digest = SHA256.hash(data: Data(credentials.joined(separator: "\n").utf8))
        return url + " " + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Statuses that remove an entry (basecamp-sdk SPEC §13 "Stale on
    /// error"): the server refused the resource, so a later cache-only read
    /// must miss rather than resurrect it. A retryable failure (a 503) keeps it.
    static let evictingStatuses: Set<Int> = [401, 403, 404, 410]

    /// The cache policy in HTTP's terms (basecamp-sdk SPEC §13 "Cache Policy
    /// and Reactive Reads"): on a GET, `cacheOnly` is `Cache-Control:
    /// only-if-cached` and `networkOnly` is `no-cache`, set before the
    /// caller's headers so a caller `Cache-Control` replaces it.
    static func applyCachePolicy(method: String, requestOptions: RequestOptions, to request: inout URLRequest) {
        guard method.uppercased() == "GET",
              let directive = requestOptions[CachePolicy.Key.self]?.directive else { return }
        request.setValue(directive, forHTTPHeaderField: "Cache-Control")
    }

    /// A cache-only GET under a client with a store (basecamp-sdk SPEC §13):
    /// the entry as a 200, or a cache miss, nothing sent and no hook fired.
    /// When the store steps aside for the call (`storeKey` nil) it is a miss,
    /// after `configure` has run and been checked as it would be before a send.
    private func cacheOnlyAnswer(
        storeKey: String?, request: URLRequest, requestOptions: RequestOptions
    ) throws -> (Data, HTTPURLResponse) {
        // Nothing is sent, so nothing else would notice a cancellation that
        // already happened: it wins over the stored answer and the miss.
        try Task.checkCancellation()
        guard let storeKey else {
            _ = try requestOptions.configured(request)
            throw FizzyError.cacheMiss(message: FizzyError.cacheMissMessage(httpStatus: nil), httpStatus: nil)
        }
        guard let entry = cache?.entry(for: storeKey), let url = request.url else {
            throw FizzyError.cacheMiss(message: FizzyError.cacheMissMessage(httpStatus: nil), httpStatus: nil)
        }
        var headers = ["Content-Type": "application/json"]
        for (name, value) in entry.headers { headers[name] = value }
        let response = HTTPURLResponse(
            url: entry.url ?? url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        return (entry.data, response)
    }

    /// A request the store takes part in skips any URLCache under the
    /// transport (basecamp-sdk SPEC §13 "Revalidated responses"). A URLCache
    /// holding the same response answers the origin's 304 to the store's
    /// `If-None-Match` with its own stored 200, so the store would never see
    /// the 304 and `observe` could never say `notModified`. The store is the
    /// cache here.
    static func bypassURLCache(_ request: inout URLRequest) {
        request.cachePolicy = .reloadIgnoringLocalCacheData
    }

    /// Stores a GET's 200 that carries an ETag, with its body headers and the
    /// URL it came from; removes the entry on a refusal. Only an answer from
    /// the URL requested is stored: a redirect's target is another resource.
    private func storeOrEvict(
        _ response: HTTPURLResponse, _ data: Data, key: String, unredirected: Bool
    ) {
        guard let cache else { return }
        if response.statusCode == 200, unredirected, let etag = response.value(forHTTPHeaderField: "ETag") {
            var bodyHeaders: [String: String] = [:]
            for name in Self.cachedBodyHeaders {
                if let value = response.value(forHTTPHeaderField: name) {
                    bodyHeaders[name] = value
                }
            }
            cache.store(key: key, data: data, etag: etag, headers: bodyHeaders, responseURL: response.url)
        } else if Self.evictingStatuses.contains(response.statusCode) {
            cache.remove(key)
        }
    }

    /// A 304 answered from `entry`, the snapshot whose validator was sent:
    /// the 304's headers win, a body header it omits comes from the entry, and
    /// the merge is stored back over that entry only.
    private func notModifiedAnswer(
        _ response: HTTPURLResponse, entry: ETagCache.Entry, key: String, cache: ETagCache, requestURL: URL
    ) -> (Data, HTTPURLResponse) {
        let cached = cache.revalidate(
            key: key, snapshot: entry,
            etag: response.value(forHTTPHeaderField: "ETag"),
            headerNames: Self.cachedBodyHeaders, responseURL: response.url,
            notModifiedValue: { response.value(forHTTPHeaderField: $0) })
        var headerFields = response.allHeaderFields as? [String: String] ?? [:]
        for (name, value) in cached.headers
        where response.value(forHTTPHeaderField: name) == nil {
            headerFields[name] = value
        }
        let synthetic = HTTPURLResponse(
            url: response.url ?? cached.url ?? requestURL, statusCode: 200,
            httpVersion: "HTTP/1.1", headerFields: headerFields)!
        return (cached.data, synthetic)
    }

    /// Sets each header on the request, replacing any same-named value.
    private static func setHeaders(_ headers: [String: String], on request: inout URLRequest) {
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    /// Performs an HTTP request with full lifecycle (auth, retry, cache, hooks).
    ///
    /// - Parameters:
    ///   - method: HTTP method.
    ///   - url: Full URL string.
    ///   - body: Optional request body data.
    ///   - retryConfig: Optional per-operation retry configuration.
    ///   - requestOptions: The call's per-call options, validated once here
    ///     and handed to the transport on every attempt.
    ///   - skipAuth: An `ExecutorRequest/skipAuth` request: no auth strategy
    ///     on any attempt (redirect hops are rebuilt from this request, so
    ///     none there either), no cookie store, no ETag cache.
    /// - Returns: A tuple of (data, HTTPURLResponse).
    package func performRequest(
        method: String,
        url: String,
        body: Data? = nil,
        contentType: String? = nil,
        retryConfig: RetryConfig? = nil,
        requestOptions: RequestOptions = .init(),
        headers: [String: String]? = nil,
        streamBody: RequestBody? = nil,
        cacheMissResponse: Bool = false,
        skipAuth: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        let answer = try await performRequestAnswer(
            method: method, url: url, body: body, contentType: contentType, retryConfig: retryConfig,
            requestOptions: requestOptions, headers: headers, streamBody: streamBody,
            cacheMissResponse: cacheMissResponse, skipAuth: skipAuth)
        return (answer.data, answer.response)
    }

    /// `performRequest`, saying whether the ETag store answered it with a 304.
    private func performRequestAnswer(
        method: String,
        url: String,
        body: Data?,
        contentType: String?,
        retryConfig: RetryConfig?,
        requestOptions: RequestOptions,
        headers: [String: String]?,
        streamBody: RequestBody?,
        cacheMissResponse: Bool,
        skipAuth: Bool
    ) async throws -> Answer {
        // Refused caller headers are a usage error before anything is sent.
        // Validated once here; the pages of a walk reuse the verdict.
        try requestOptions.validate()

        let effectiveConfig = retryConfig ?? .default

        guard let requestURL = URL(string: url) else {
            throw FizzyError.usage(message: "Invalid URL: \(url)", hint: nil)
        }

        try Self.requireSecureTransport(
            requestURL, allowInsecure: config.allowInsecure, developmentHosts: config.developmentHTTPHosts)

        var request = URLRequest(url: requestURL)
        request.httpMethod = method
        request.timeoutInterval = config.timeoutInterval

        // Set auth and standard headers. An ExecutorRequest's headers are the
        // complete set (the SDK's and the caller's), set below, after the
        // ETag validator, so each goes out once. The names the auth strategy
        // set are recorded for the ETag cache's key, across re-authentications.
        var authHeaderNames = try await authenticate(&request, skipAuth: skipAuth)
        if headers == nil {
            request.setValue(config.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if body != nil {
                request.setValue(contentType ?? "application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        request.httpBody = body

        // ETag cache: add If-None-Match for GET requests. The entry is read
        // once, as the snapshot a 304 is answered from: the ETag sent and the
        // body and page headers restored all come from it. The cache takes
        // part only in a plain call: with a caller header or `configure` it
        // adds nothing, answers nothing and stores nothing.
        // Nor does it take part when the headers it was handed carry a
        // credential or validator the SDK never sets on a read: a wrapper's
        // Authorization or Cookie is another identity, and its If-None-Match
        // or If-Modified-Since another revalidation, and an entry keyed by
        // the auth strategy's credential would answer their 304 with a body
        // it never named, or store their answer for this client's next read.
        // Each entry belongs to one identity: it is keyed by the URL and the
        // credential the auth strategy put on the request (see `cacheKey`),
        // read afresh on every attempt, since a retry re-authenticates and
        // its token may be another identity's.
        // Nor for a request sent without the client's auth: its entries
        // would be keyed by no credential, shared with any other such read.
        let isGET = method.uppercased() == "GET"
        let cache = isGET && !skipAuth && requestOptions.allowsETagCache && !Self.carriesIdentityOrValidator(headers)
            ? self.cache : nil
        // On `request` itself, the redirect base, so a followed hop skips it too.
        if cache != nil { Self.bypassURLCache(&request) }

        // The cache policy's directive goes on before the caller's headers
        // (and an ExecutorRequest's set, which may carry it already), so a
        // caller Cache-Control replaces it (basecamp-sdk SPEC §13 "Order on
        // each request").
        Self.applyCachePolicy(method: method, requestOptions: requestOptions, to: &request)

        // An ExecutorRequest's headers are the complete set, the SDK's and
        // the caller's, as built or as a wrapping executor left them: set
        // here once, over the auth strategy's, for the first attempt.
        if let headers { Self.setHeaders(headers, on: &request) }
        if let length = streamBody?.length {
            request.setValue(String(length), forHTTPHeaderField: "Content-Length")
        }

        // The given headers ride every attempt over the auth strategy's
        // (a caller's owned ones were refused above): a re-authentication
        // before a retry must not displace a same-named header. From an
        // ExecutorRequest, its whole set as handed over, so whatever a
        // wrapping executor set, changed or removed holds on every attempt as
        // on the first, not only the names the caller's options carry.
        let callerHeaders = headers ?? requestOptions.headers

        // With a store, a cache-only GET never reaches the network
        // (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads"): it is
        // answered from the store, or is a cache miss, never retried, and
        // always a miss when the store steps aside for this call.
        if isGET, self.cache != nil, requestOptions[CachePolicy.Key.self] == .cacheOnly {
            var keyed = request
            Self.setHeaders(callerHeaders, on: &keyed)
            let storeKey = cache != nil
                ? Self.cacheKey(url: url, credentialsOf: keyed, authHeaderNames: authHeaderNames) : nil
            return Answer(try cacheOnlyAnswer(storeKey: storeKey, request: keyed, requestOptions: requestOptions))
        }

        // Retry loop
        let maxAttempts = max(config.enableRetry ? effectiveConfig.maxAttempts : 1, 1)

        for attempt in 1...maxAttempts {
            let info = RequestInfo(method: method, url: url, attempt: attempt)

            // The store's entry for this attempt's identity, read once as the
            // snapshot a 304 is answered from. Its validator goes on `request`
            // itself, the redirect base too, and is taken off again when this
            // identity has no entry, so an earlier attempt's never rides along.
            // Keyed by the credentials the SDK built this attempt with.
            var keyed = request
            Self.setHeaders(callerHeaders, on: &keyed)
            let cacheKey = cache != nil
                ? Self.cacheKey(url: url, credentialsOf: keyed, authHeaderNames: authHeaderNames) : nil
            let revalidating = cacheKey.flatMap { cache?.entry(for: $0) }
            var transportOptions = requestOptions
            let witness = RequestOptions.RedirectWitness()
            transportOptions.redirectWitness = witness
            if cacheKey != nil {
                if let revalidating, !revalidating.etag.isEmpty {
                    request.setValue(revalidating.etag, forHTTPHeaderField: "If-None-Match")
                    transportOptions.dropsSDKValidatorOnRedirect = true
                } else {
                    request.setValue(nil, forHTTPHeaderField: "If-None-Match")
                }
            }

            // Each attempt starts from the SDK's copy, re-authenticated on a
            // retry: then the caller's headers over it, so a header the auth
            // strategy set again cannot displace a same-named caller header on
            // a later attempt; then configure, last, so it never sees its own
            // previous edit. Applied before the start hook and outside the
            // do/catch below: a configure that moved the origin or the method
            // is a usage error, not a transport failure to retry, and no
            // attempt was started.
            var withCallerHeaders = request
            Self.setHeaders(callerHeaders, on: &withCallerHeaders)
            var outgoing = try requestOptions.configured(withCallerHeaders)
            // A file or stream body is opened fresh for each attempt and read
            // as it is sent, never into memory.
            if let streamBody { outgoing.httpBodyStream = try streamBody.makeStream() }

            // Notify hooks
            safeInvokeHooks { $0.onRequestStart(info) }

            let startTime = CFAbsoluteTimeGetCurrent()
            // Set when a retryable status ended this attempt. The backoff and
            // re-authentication run after the do/catch: the attempt is already
            // ended, so a cancellation in the sleep or an auth failure is not
            // a transport failure of it to end again, or to retry.
            var statusRetryDelay: TimeInterval?
            // Whether this attempt's end hook ran, so a FizzyError thrown after it
            // (a refused redirect, a cache miss) does not end the attempt twice.
            var ended = false

            do {
                let (data, response) = try await transport.data(
                    for: outgoing,
                    requestOptions: transportOptions.redirecting(from: request, callerHeaders: callerHeaders))

                guard let httpResponse = response as? HTTPURLResponse else {
                    throw FizzyError.network(message: "Invalid response type", cause: nil)
                }

                let durationMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)

                // Handle 304 Not Modified -- return cached data with a synthetic 200 response.
                // The 304's headers win; a body header it omits (a page's Link or
                // X-Total-Count) comes from the cached entry, so a repeated page read
                // still reports the cached page's continuation. The answer is rebuilt
                // from the entry the request revalidated, and the merge is stored back
                // only over that entry, so a later 304 restores the latest continuation
                // without rolling back a newer response stored meanwhile.
                // Only a 304 from the URL the entry is for answers from it: a
                // redirect's target is another resource, whatever its ETag.
                let unredirected = Self.isUnredirected(httpResponse, requestURL: requestURL, witness: witness)
                if httpResponse.statusCode == 304, let cache, let cacheKey, let revalidating,
                   !revalidating.etag.isEmpty, unredirected {
                    safeInvokeHooks {
                        $0.onRequestEnd(info, result: RequestResult(
                            statusCode: 200, durationMs: durationMs, fromCache: true))
                    }
                    // A revalidation, for observe's notModified (basecamp-sdk
                    // SPEC §13 "Reactive reads"). A redirected 304 never gets
                    // here: it is not answered from the store, so not one.
                    return Answer(notModifiedAnswer(
                        httpResponse, entry: revalidating, key: cacheKey, cache: cache, requestURL: requestURL),
                        notModified: true)
                }

                // Store a GET's 200 with an ETag; a refusal removes the entry.
                if let cacheKey {
                    storeOrEvict(httpResponse, data, key: cacheKey, unredirected: unredirected)
                }

                ended = true
                safeInvokeHooks {
                    $0.onRequestEnd(info, result: RequestResult(
                        statusCode: httpResponse.statusCode, durationMs: durationMs))
                }

                try refuseOffOriginRedirect(httpResponse, requestURL: requestURL)

                // Check if we should retry
                let statusCode = httpResponse.statusCode
                // A 504 answering only-if-cached is a cache miss, never
                // retried, whatever the retry set says. Read from the request
                // as sent, after configure. The default executor hands it
                // back as it came, for its caller to map.
                if statusCode == 504,
                   FizzyError.directivesIncludeOnlyIfCached(outgoing.value(forHTTPHeaderField: "Cache-Control")) {
                    if cacheMissResponse { return Answer(data, httpResponse) }
                    throw FizzyError.cacheMiss(message: FizzyError.cacheMissMessage(httpStatus: 504), httpStatus: 504)
                }
                // A 3xx answering a write is the answer (the transport never
                // follows it), whatever the retry set lists: a resend would
                // only repeat the write to the URL that redirected it.
                let upper = method.uppercased()
                if (300...399).contains(statusCode), upper != "GET", upper != "HEAD" {
                    return Answer(data, httpResponse)
                }
                if effectiveConfig.retryOn.contains(statusCode), attempt < maxAttempts {
                    let delaySeconds = calculateDelay(
                        attempt: attempt,
                        baseDelayMs: effectiveConfig.baseDelayMs,
                        backoff: effectiveConfig.backoff,
                        retryAfterHeader: httpResponse.value(forHTTPHeaderField: "Retry-After"),
                        statusCode: statusCode
                    )
                    let error = FizzyError.fromHTTPResponse(
                        status: statusCode, data: data,
                        headers: httpResponse.allHeaderFields as? [String: String] ?? [:],
                        requestId: httpResponse.value(forHTTPHeaderField: "X-Request-Id")
                    )
                    safeInvokeHooks { $0.onRetry(info, attempt: attempt, error: error, delaySeconds: delaySeconds) }
                    statusRetryDelay = delaySeconds
                } else {
                    return Answer(data, httpResponse)
                }

            } catch let error as FizzyError {
                // The transport's own verdict, rethrown — with a .network's
                // cause projected like a raw failure (SPEC §9), since a
                // transport wrapping URLSession chains its URLError. One
                // thrown before a response was read (URLSessionTransport's
                // refusal of a redirect hop configure moved) ends the
                // attempt it started, with no status.
                if !ended {
                    let durationMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                    safeInvokeHooks {
                        $0.onRequestEnd(info, result: RequestResult(statusCode: 0, durationMs: durationMs))
                    }
                }
                throw Self.projectedTransportError(error)
            } catch {
                // Network-level error. Projected once, before anything
                // renders it (SPEC §9): the retry hook and the cause chain see
                // the same URL-free shape.
                let error = Self.projectedTransportError(error)
                if !ended {
                    let durationMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                    safeInvokeHooks {
                        $0.onRequestEnd(info, result: RequestResult(statusCode: 0, durationMs: durationMs))
                    }
                }

                // Cancellation is terminal, not a transport blip: retrying
                // would announce and start an attempt the caller abandoned.
                if Self.isCancellation(error) { throw CancellationError() }

                // URLSession answers an only-if-cached request it has nothing
                // stored for with this error instead of a 504: the same miss.
                if Self.isCacheLoadRefusal(error),
                   FizzyError.directivesIncludeOnlyIfCached(outgoing.value(forHTTPHeaderField: "Cache-Control")) {
                    throw FizzyError.cacheMiss(message: FizzyError.cacheMissMessage(httpStatus: nil), httpStatus: nil)
                }

                if attempt < maxAttempts {
                    let delaySeconds = calculateDelay(
                        attempt: attempt,
                        baseDelayMs: effectiveConfig.baseDelayMs,
                        backoff: effectiveConfig.backoff,
                        retryAfterHeader: nil,
                        statusCode: nil
                    )
                    safeInvokeHooks {
                        $0.onRetry(info, attempt: attempt, error: error, delaySeconds: delaySeconds)
                    }
                    try await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                    try Task.checkCancellation()
                    continue
                }

                throw FizzyError.network(message: "Network error", cause: error)
            }

            if let delaySeconds = statusRetryDelay {
                try await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                // Re-authenticate for retry (e.g. refresh expired token)
                authHeaderNames.formUnion(try await authenticate(&request, skipAuth: skipAuth))
                // A token provider that ignores cancellation must not let a
                // new attempt start after it.
                try Task.checkCancellation()
            }
        }

        // Should not reach here, but just in case
        throw FizzyError.network(message: "Request failed after \(maxAttempts) attempts", cause: nil)
    }

    // MARK: - Download hop 1

    /// A download's hop 1 on the default stack (`UploadsService/download(_:)`):
    /// a GET with the auth strategy's credential and the request's headers
    /// (the `User-Agent` alone) and nothing else: no ETag cache, no
    /// `URLCache`, and no redirect followed, so a redirect comes back as the
    /// answer for the caller to dispatch on. Resent on a network error and on
    /// the policy's statuses (429, 502, 503, 504; never 500), honouring
    /// `Retry-After` at each (a wait no sleep can represent hands the answer
    /// back instead); a non-retryable `FizzyError` is never resent. A 2xx
    /// answered from another URL than the one sent (a transport of the app's
    /// that followed the redirect) is a usage error.
    /// `FizzyConfig/timeoutInterval` is the request's `timeoutInterval`:
    /// URLSession's idle timer, so it bounds the wait for the answer, and a
    /// direct 2xx's body only where it delivers no byte for that long. Hooks
    /// and errors render the URL as its origin alone.
    private func performDownloadHop(_ request: ExecutorRequest) async throws -> Answer {
        let url = request.url
        try Self.requireSecureTransport(
            url, allowInsecure: config.allowInsecure, developmentHosts: config.developmentHTTPHosts)
        let display = Self.origin(of: url)
        let policy = request.retryPolicy
        let maxAttempts = max(policy.maxAttempts, 1)
        var options = RequestOptions()
        options.followsNoRedirect = true

        for attempt in 1...maxAttempts {
            var outgoing = URLRequest(url: url)
            outgoing.httpMethod = "GET"
            outgoing.timeoutInterval = config.timeoutInterval
            Self.bypassURLCache(&outgoing)
            // Outside the do/catch, as for any request: what the auth
            // strategy throws is its own, never resent.
            try await authenticate(&outgoing, skipAuth: request.skipAuth)
            Self.setHeaders(request.headers, on: &outgoing)
            try Task.checkCancellation()

            let info = RequestInfo(method: "GET", url: display, attempt: attempt)
            safeInvokeHooks { $0.onRequestStart(info) }
            let startTime = CFAbsoluteTimeGetCurrent()
            func ended(_ status: Int) {
                let durationMs = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                safeInvokeHooks { $0.onRequestEnd(info, result: RequestResult(statusCode: status, durationMs: durationMs)) }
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
                    return Answer(data, http)
                }
                failure = FizzyError.fromHTTPResponse(
                    status: status, data: data, headers: http.allHeaderFields as? [String: String] ?? [:],
                    requestId: http.value(forHTTPHeaderField: "X-Request-Id"))
                delay = Self.downloadRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                // A wait no sleep can represent is not waited for: the
                // answer is handed back as the last one would be, before any
                // retry is announced.
                if let delay, Self.sleepNanoseconds(delay) == nil { return Answer(data, http) }
            case .failure(let error):
                ended(0)
                if Self.isCancellation(error) || Task.isCancelled { throw CancellationError() }
                if let fizzyError = error as? FizzyError {
                    // The transport's own verdict: resent only when it says
                    // a resend can help.
                    let projected = Self.downloadProjected(fizzyError)
                    guard fizzyError.isRetryable, attempt < maxAttempts else { throw projected }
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
            safeInvokeHooks { $0.onRetry(info, attempt: attempt, error: failure, delaySeconds: seconds) }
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
    package static func sleepNanoseconds(_ seconds: TimeInterval) -> UInt64? {
        let nanoseconds = seconds * 1_000_000_000
        guard nanoseconds.isFinite, nanoseconds >= 0, nanoseconds < Double(UInt64.max) else { return nil }
        return UInt64(nanoseconds)
    }

    /// Whether two URLs name the same resource: the same origin and the same
    /// percent-encoded path and query, byte for byte (hop 2's rule,
    /// `UploadsService.isSameResource`), but that an empty path is "/", as
    /// URLSession reports a URL sent with none.
    package static func isSameResource(_ a: URL, _ b: URL) -> Bool {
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
    package static func downloadNetworkError(_ error: any Error, origin: String) -> FizzyError {
        let timedOut = (error as? URLError)?.code == .timedOut
        return .network(
            message: timedOut ? "The download request to \(origin) timed out" : "The download request to \(origin) failed",
            cause: downloadProjectedCause(error))
    }

    /// A `FizzyError` a download's hop 1 met (the transport's own, or one it
    /// wrapped), with a `.network` cause projected to the URL's origin.
    package static func downloadProjected(_ error: FizzyError) -> FizzyError {
        guard case .network(let message, let cause) = error else { return error }
        return .network(message: message, cause: cause.flatMap(downloadProjectedCause))
    }

    /// A failure as a download may carry it: a `URLError` keeps its code and
    /// its failing URL's origin alone; a `.network` its message with its
    /// cause projected; anything else only its domain and code, since its
    /// description is the transport's text.
    package static func downloadProjectedCause(_ error: any Error) -> (any Error & Sendable)? {
        downloadProjectedCause(error, depth: 0)
    }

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
            guard let cause, depth < maxCauseChainDepth else { return FizzyError.network(message: message, cause: nil) }
            return FizzyError.network(message: message, cause: downloadProjectedCause(cause, depth: depth + 1))
        }
        if error is CancellationError { return CancellationError() }
        let nsError = error as NSError
        return NSError(domain: nsError.domain, code: nsError.code)
    }

    /// Fetches a pagination follow-up page using the same auth context.
    ///
    /// The page is the SDK's request, not the caller's, but it is part of the
    /// same call: same caller headers, same `configure`, same options at the
    /// transport. Validated by `performRequest` before the first page.
    package func fetchPage(
        url: String, requestOptions: RequestOptions = .init(), headers: [String: String]? = nil,
        cacheMissResponse: Bool = false, skipAuth: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        let answer = try await fetchPageAnswer(
            url: url, requestOptions: requestOptions, headers: headers,
            cacheMissResponse: cacheMissResponse, skipAuth: skipAuth)
        return (answer.data, answer.response)
    }

    /// `fetchPage`, saying whether the ETag store answered it with a 304.
    private func fetchPageAnswer(
        url: String, requestOptions: RequestOptions, headers: [String: String]?,
        cacheMissResponse: Bool, skipAuth: Bool
    ) async throws -> Answer {
        guard let requestURL = URL(string: url) else {
            throw FizzyError.usage(message: "Invalid pagination URL: \(url)", hint: nil)
        }

        try Self.requireSecureTransport(
            requestURL, allowInsecure: config.allowInsecure, developmentHosts: config.developmentHTTPHosts)

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.timeoutInterval = config.timeoutInterval

        let authHeaderNames = try await authenticate(&request, skipAuth: skipAuth)
        // The SDK's request, before the caller's headers: what a redirect hop
        // is rebuilt from.
        var sdkRequest = request
        if headers == nil {
            sdkRequest.setValue(config.userAgent, forHTTPHeaderField: "User-Agent")
            sdkRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        // The call's cache policy rides every page (basecamp-sdk SPEC §13),
        // before the caller's headers so a caller Cache-Control replaces it.
        Self.applyCachePolicy(method: "GET", requestOptions: requestOptions, to: &sdkRequest)
        let callerHeaders = headers ?? requestOptions.headers
        request = sdkRequest
        Self.setHeaders(callerHeaders, on: &request)

        // A follow-up page goes through the store as the first page does,
        // under the same rule (basecamp-sdk SPEC §13 "Cache Policy and
        // Reactive Reads"): keyed by its URL and the credentials the SDK built it with,
        // revalidated, stored, evicted on a refusal; a cache-only walk is
        // answered page by page from it, or misses, sending nothing.
        let usesStore = cache != nil && !skipAuth && requestOptions.allowsETagCache
            && !Self.carriesIdentityOrValidator(headers)
        let storeKey = usesStore
            ? Self.cacheKey(url: url, credentialsOf: request, authHeaderNames: authHeaderNames) : nil
        if cache != nil, requestOptions[CachePolicy.Key.self] == .cacheOnly {
            return Answer(try cacheOnlyAnswer(storeKey: storeKey, request: request, requestOptions: requestOptions))
        }
        let revalidating = storeKey.flatMap { cache?.entry(for: $0) }
        var transportOptions = requestOptions
        let witness = RequestOptions.RedirectWitness()
        transportOptions.redirectWitness = witness
        if storeKey != nil {
            Self.bypassURLCache(&sdkRequest)
            Self.bypassURLCache(&request)
        }
        if let revalidating, !revalidating.etag.isEmpty {
            sdkRequest.setValue(revalidating.etag, forHTTPHeaderField: "If-None-Match")
            request.setValue(revalidating.etag, forHTTPHeaderField: "If-None-Match")
            transportOptions.dropsSDKValidatorOnRedirect = true
        }

        // Outside the do/catch: a configure that moved the origin is a usage
        // error, thrown before the page is sent, not a transport failure.
        let outgoing = try requestOptions.configured(request)

        let data: Data
        let response: URLResponse
        let onlyIfCached = FizzyError.directivesIncludeOnlyIfCached(outgoing.value(forHTTPHeaderField: "Cache-Control"))
        do {
            (data, response) = try await transport.data(
                for: outgoing,
                requestOptions: transportOptions.redirecting(from: sdkRequest, callerHeaders: callerHeaders))
        } catch {
            // A follow-up page's URL carries the server's query; the failure
            // propagates as the caller has always seen it, projected.
            let error = Self.projectedTransportError(error)
            if Self.isCancellation(error) { throw CancellationError() }
            if onlyIfCached, Self.isCacheLoadRefusal(error) {
                throw FizzyError.cacheMiss(message: FizzyError.cacheMissMessage(httpStatus: nil), httpStatus: nil)
            }
            throw error
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw FizzyError.network(message: "Invalid response type", cause: nil)
        }

        try refuseOffOriginRedirect(httpResponse, requestURL: requestURL)

        if httpResponse.statusCode == 504, onlyIfCached, !cacheMissResponse {
            throw FizzyError.cacheMiss(message: FizzyError.cacheMissMessage(httpStatus: 504), httpStatus: 504)
        }

        if let storeKey, let cache {
            let unredirected = Self.isUnredirected(httpResponse, requestURL: requestURL, witness: witness)
            if httpResponse.statusCode == 304, let revalidating, !revalidating.etag.isEmpty, unredirected {
                return Answer(notModifiedAnswer(
                    httpResponse, entry: revalidating, key: storeKey, cache: cache, requestURL: requestURL),
                    notModified: true)
            }
            storeOrEvict(httpResponse, data, key: storeKey, unredirected: unredirected)
        }

        return Answer(data, httpResponse)
    }

    /// The auth strategy over `request`, or, for a request sent without the
    /// client's auth (`ExecutorRequest/skipAuth`), nothing of it: no strategy
    /// call, so no token fetched or refreshed, and the cookie store kept out, so
    /// the request's own `Cookie` is the only one sent and a `Set-Cookie` in
    /// its answer is not stored for the app's later requests.
    ///
    /// Returns the lowercased names of the headers the strategy set or
    /// changed: the credentials the ETag cache keys an entry by.
    @discardableResult
    private func authenticate(_ request: inout URLRequest, skipAuth: Bool) async throws -> Set<String> {
        if skipAuth {
            request.httpShouldHandleCookies = false
            return []
        }
        let before = Self.lowercasedHeaders(request)
        try await authStrategy.authenticate(&request)
        let after = Self.lowercasedHeaders(request)
        return Set(after.filter { before[$0.key] != $0.value }.keys)
    }

    private static func lowercasedHeaders(_ request: URLRequest) -> [String: String] {
        Dictionary((request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }) { _, last in last }
    }

    /// Credentials go only to the API origin, and never to a URL carrying
    /// userinfo: an `ExecutorRequest` for one, or for any
    /// other is refused as `usage` before the auth strategy runs or anything
    /// is sent. A wrapper can hand the default stack any URL, and this stack
    /// authenticates whatever it sends. Loopback is the one exception, as in
    /// the other SDKs' default executors: the shipped conformance suite serves
    /// from 127.0.0.1 and runs against an executor configured for the real
    /// API, so a local server on any port gets this stack's credential. That
    /// waiver is loopback's alone: a `FizzyConfig.developmentHTTPHosts` host
    /// is exempt from HTTPS only, so it must be the base URL's origin here.
    /// The refusal names only the origin, since the path and query can be signed.
    private func refuseOffOrigin(_ url: URL) throws {
        // A URL naming a user or password is refused first, on any origin:
        // the transport can turn userinfo into credentials of its own. The
        // refusal names neither, nor the path or query.
        if carriesUserinfo(url.absoluteString) {
            throw FizzyError.usage(
                message: "The default executor refuses a URL carrying credentials (userinfo)",
                hint: "Authenticate through the client's auth strategy, never the URL")
        }
        if Self.isLoopback(url) || isSameOrigin(url.absoluteString, config.baseURL) { return }
        throw FizzyError.usage(
            message: "The default executor sends only API requests; \(Self.origin(of: url)) is not the configured base URL's origin",
            hint: "Send requests for other origins through your own HTTP stack")
    }

    /// localhost, a `.localhost` name (RFC 6761), 127.0.0.1 or ::1.
    static func isLoopback(_ url: URL) -> Bool {
        guard var host = url.host?.lowercased() else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return isLoopbackHost(host)
    }

    /// localhost, a `.localhost` name (RFC 6761), 127.0.0.1 or ::1, in any
    /// letter case: the host rule `isLoopback` applies, for a host already
    /// split from its URL (the URL resolver's origins).
    static func isLoopbackHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1" || host == "::1"
    }

    /// The statuses a Location rides on.
    private static let redirectStatuses: Set<Int> = [301, 302, 303, 307, 308]

    /// Refuses a redirect off the API origin, or to a URL carrying userinfo, rather
    /// than read it as the answer. `URLSessionTransport` hands such a redirect back
    /// unfollowed, and a custom `Transport` may too; Fizzy's API never redirects off
    /// its origin. The error names only the target's origin, since a redirect's path
    /// and query can be signed, and never its userinfo.
    ///
    /// A redirect this lets through is a same-origin one `URLSessionTransport`
    /// handed back because it answers a write (any method but GET or HEAD), which
    /// is then mapped as the status it is. A loopback request's chain stays on
    /// the loopback origin it started on, and only there: `refuseOffOrigin`
    /// waives loopback for the default executor (the shipped conformance suite
    /// serves from 127.0.0.1 while the executor is configured for the real API),
    /// and the transport follows only hops on the first request's origin. A
    /// redirect from loopback anywhere else, the configured API origin
    /// included, is refused.
    private func refuseOffOriginRedirect(_ response: HTTPURLResponse, requestURL: URL) throws {
        guard Self.redirectStatuses.contains(response.statusCode),
              let location = response.value(forHTTPHeaderField: "Location"), !location.isEmpty else { return }
        guard let target = URL(string: location, relativeTo: response.url ?? requestURL)?.absoluteURL else {
            throw FizzyError.usage(message: "Redirect to an unparsable Location refused", hint: nil)
        }
        if carriesUserinfo(target.absoluteString) {
            throw FizzyError.usage(message: "Redirect to a URL carrying credentials refused", hint: nil)
        }
        let allowedOrigin = Self.isLoopback(requestURL) ? requestURL.absoluteString : config.baseURL
        if !isSameOrigin(target.absoluteString, allowedOrigin) {
            throw FizzyError.usage(message: "Redirect off the Fizzy origin to \(Self.origin(of: target)) refused", hint: nil)
        }
    }

    /// A URL's scheme, host and any non-default port.
    package static func origin(of url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let name = url.host?.lowercased() ?? ""
        // An IPv6 literal is bracketed, or its colons read as the port's.
        let host = name.contains(":") && !name.hasPrefix("[") ? "[\(name)]" : name
        let defaultPort = (scheme == "https" && url.port == 443) || (scheme == "http" && url.port == 80)
        if let port = url.port, !defaultPort { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    // MARK: - Outcome classification

    /// Whether an error is cooperative cancellation: Swift's
    /// `CancellationError`, or `URLError(.cancelled)` (how URLSession reports
    /// a cancelled task), raw or as a `.network` cause. The walk is bounded,
    /// since the cause chain is caller-supplied.
    package static func isCancellation(_ error: any Error) -> Bool {
        var current: (any Error)? = error
        for _ in 0..<maxCauseChainDepth {
            guard let candidate = current else { return false }
            if candidate is CancellationError { return true }
            if (candidate as? URLError)?.code == .cancelled { return true }
            guard let fizzyError = candidate as? FizzyError, case .network(_, let cause) = fizzyError else { return false }
            current = cause
        }
        return false
    }

    /// URLSession's "nothing stored for this only-if-cached request"
    /// (`URLError.cannotLoadFromNetwork`), raw or as a `.network` cause.
    static func isCacheLoadRefusal(_ error: any Error) -> Bool {
        if (error as? URLError)?.code == .cannotLoadFromNetwork { return true }
        if case .network(_, let cause)? = error as? FizzyError, (cause as? URLError)?.code == .cannotLoadFromNetwork {
            return true
        }
        return false
    }

    // MARK: - Transport error projection (SPEC §9)

    /// How far ``projectedTransportError(_:depth:)`` follows a `.network`
    /// cause chain. Any real chain is one or two links deep; the bound keeps a
    /// caller-built cycle from spinning.
    private static let maxCauseChainDepth = 8

    /// Projection of a transport failure before it becomes the SDK's error or
    /// reaches a hook. `URLError` carries the failing URL in its `userInfo` —
    /// `NSURLErrorFailingURLErrorKey`, its string twin, and the session task's
    /// own description — and Swift's default rendering of
    /// `.network(message:cause:)` prints all of it, query included, which on a
    /// signed URL is the credential. The error is rebuilt from parts this SDK
    /// chooses: the same code, so a caller's `URLError` matching classifies it
    /// as before, and the failing URL as origin and
    /// path — never its query, userinfo or fragment. A transport that already
    /// speaks `.network` keeps its message and has its cause projected the same
    /// way. Any other error is the transport's own diagnostic and passes
    /// through unchanged.
    static func projectedTransportError(_ error: any Error, depth: Int = 0) -> any Error {
        if let urlError = error as? URLError {
            // Nothing the transport wrote survives — not even its description,
            // which a custom Transport can build around the URL; the code is
            // the diagnostic, and Foundation describes it on its own.
            var userInfo: [String: Any] = [:]
            let failingURL = urlError.failingURL?.absoluteString
                ?? urlError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String
            if let failingURL, let projected = URL(string: stripQueryAndFragment(failingURL)) {
                userInfo[NSURLErrorFailingURLErrorKey] = projected
                userInfo[NSURLErrorFailingURLStringErrorKey] = projected.absoluteString
            }
            return URLError(urlError.code, userInfo: userInfo)
        }
        if let fizzyError = error as? FizzyError, case .network(let message, let cause) = fizzyError {
            guard let cause, depth < maxCauseChainDepth else { return FizzyError.network(message: message, cause: nil) }
            return FizzyError.network(message: message, cause: projectedTransportError(cause, depth: depth + 1))
        }
        return error
    }

    /// Renders a URL as origin and path only — no userinfo, no query (where a
    /// signed credential rides), no fragment. Rebuilt from a parse; a URL with
    /// no complete origin renders as the fixed token, never as any of its own
    /// text.
    private static func stripQueryAndFragment(_ url: String) -> String {
        guard var components = URLComponents(string: url),
              components.scheme != nil,
              let host = components.host, !host.isEmpty
        else { return "unparsable" }
        // Cleared on the components rather than re-interpolated, so a host or
        // path with a percent-encoded delimiter keeps its encoding instead of
        // being reparsed as a query, fragment or userinfo boundary.
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? "unparsable"
    }

    // MARK: - Private

    private func calculateDelay(
        attempt: Int,
        baseDelayMs: UInt64,
        backoff: RetryBackoff,
        retryAfterHeader: String?,
        statusCode: Int?
    ) -> TimeInterval {
        // For 429, respect Retry-After header
        if statusCode == 429, let retryAfter = FizzyError.parseRetryAfter(retryAfterHeader) {
            return TimeInterval(retryAfter)
        }

        let base: UInt64
        switch backoff {
        case .exponential:
            base = baseDelayMs * (1 << UInt64(attempt - 1))
        case .linear:
            base = baseDelayMs * UInt64(attempt)
        case .constant:
            base = baseDelayMs
        }

        // Add jitter (0-100ms)
        let jitter = UInt64.random(in: 0...Self.maxJitterMs)
        return TimeInterval(base + jitter) / 1000.0
    }

    private func safeInvokeHooks(_ invoke: (any FizzyHooks) -> Void) {
        invoke(hooks)
    }

    /// Ensures the URL uses HTTPS (or localhost, a `.localhost` name (RFC 6761),
    /// or a listed development host, for development), as every other SDK does.
    ///
    /// A scheme check only. A listed development host passes it on any port,
    /// but it still has to pass every same-origin check: `perform` runs
    /// `refuseOffOrigin` before this, and a Link or redirect is held to the
    /// request's or base URL's origin, so this never stands in for one.
    ///
    /// - Parameters:
    ///   - url: The URL to validate.
    ///   - allowInsecure: When `true`, skip enforcement (for self-hosted instances).
    ///   - developmentHosts: `FizzyConfig.developmentHTTPHosts` (lowercased):
    ///     hosts that may use plain HTTP, matched exactly on the host
    ///     `URL` parses, any port.
    package static func requireSecureTransport(
        _ url: URL, allowInsecure: Bool = false, developmentHosts: Set<String> = []
    ) throws {
        if allowInsecure { return }
        let scheme = url.scheme?.lowercased()
        if scheme == "https" { return }
        if scheme == "http", let host = url.host?.lowercased(),
           host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1" || host == "::1"
            || developmentHosts.contains(host) { return }
        throw FizzyError.usage(
            message: "Fizzy SDK requires HTTPS. Got: \(url.scheme ?? "nil")://\(url.host ?? "")",
            hint: "Use https:// for the base URL. HTTP is only allowed for localhost (a .localhost name included) and FizzyConfig.developmentHTTPHosts."
        )
    }
}

// MARK: - Retry Configuration

/// Per-operation retry configuration, sourced from behavior-model.json.
public struct RetryConfig: Sendable {
    /// Maximum number of attempts (including the initial request).
    public let maxAttempts: Int
    /// Base delay in milliseconds between retries.
    public let baseDelayMs: UInt64
    /// Backoff strategy.
    public let backoff: RetryBackoff
    /// HTTP status codes that trigger a retry.
    public let retryOn: Set<Int>

    public init(maxAttempts: Int, baseDelayMs: UInt64, backoff: RetryBackoff, retryOn: Set<Int>) {
        self.maxAttempts = maxAttempts
        self.baseDelayMs = baseDelayMs
        self.backoff = backoff
        self.retryOn = retryOn
    }

    /// Default retry configuration: 3 attempts, exponential backoff, retry on 429/503.
    public static let `default` = RetryConfig(
        maxAttempts: 3,
        baseDelayMs: 1_000,
        backoff: .exponential,
        retryOn: [429, 503]
    )
}

/// Backoff strategy for retries.
public enum RetryBackoff: String, Sendable {
    case exponential
    case linear
    case constant
}
