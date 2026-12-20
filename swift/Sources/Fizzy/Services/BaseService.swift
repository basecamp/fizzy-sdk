import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import CoreFoundation

/// Base class for all Fizzy API services.
///
/// Provides shared functionality for making API requests, handling errors,
/// automatic pagination via Link headers, and hooks integration.
///
/// Generated services inherit from this class. The `request()`, `requestVoid()`,
/// and `requestPaginated()` methods handle the full operation lifecycle.
open class BaseService: @unchecked Sendable {
    /// The account client this service is bound to.
    public let accountClient: AccountClient

    /// Creates a service bound to an account client.
    public init(accountClient: AccountClient) {
        self.accountClient = accountClient
    }

    // MARK: - Request Methods

    /// Executes an API request and decodes the response.
    ///
    /// Handles error mapping, hooks lifecycle (operation start/end),
    /// and response deserialization.
    ///
    /// - Parameters:
    ///   - info: Operation metadata for hooks.
    ///   - method: HTTP method.
    ///   - path: URL path relative to the base (e.g., "/boards.json").
    ///   - body: Optional encodable request body.
    ///   - retryConfig: Optional per-operation retry configuration.
    ///   - requestOptions: The call's per-call options, carried to the
    ///     transport on every request the call makes.
    /// - Returns: The decoded response.
    public func request<T: Decodable & Sendable>(
        _ info: OperationInfo,
        method: String,
        path: String,
        body: (any Encodable & Sendable)? = nil,
        contentType: String? = nil,
        retryConfig: RetryConfig? = nil,
        requestOptions: RequestOptions = .init()
    ) async throws -> T {
        let startTime = CFAbsoluteTimeGetCurrent()

        safeInvokeHooks { $0.onOperationStart(info) }

        do {
            let bodyData: Data?
            if contentType != nil {
                bodyData = body as? Data
            } else {
                bodyData = try body.map { try Self.encoder.encode($0) }
            }
            let url = accountClient.baseURL + path

            let (data, _) = try await send(
                info, method: method, url: url, body: bodyData, contentType: contentType,
                retryConfig: retryConfig, requestOptions: requestOptions)

            let durationMs = millisSince(startTime)

            let decoded = try Self.decoder.decode(T.self, from: data)
            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs)) }
            return decoded
        } catch {
            let durationMs = millisSince(startTime)
            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs, error: error)) }
            throw error
        }
    }

    /// Executes an API request whose success is either a decoded response or
    /// 204 No Content with no body: the operations the spec marks
    /// `x-fizzy-no-content-success` (UpdateBoard, when the update removes the
    /// caller's own access to the board).
    ///
    /// Returns nil on a 204, and decodes every other success as `request`
    /// does, so an empty 200 is still a decoding error rather than a silent
    /// nil. Hooks and error mapping are `request`'s.
    ///
    /// - Parameters:
    ///   - info: Operation metadata for hooks.
    ///   - method: HTTP method.
    ///   - path: URL path relative to the base.
    ///   - body: Optional encodable request body.
    ///   - retryConfig: Optional per-operation retry configuration.
    ///   - requestOptions: The call's per-call options, carried to the
    ///     transport on every request the call makes.
    /// - Returns: The decoded response, or nil when the server answered 204.
    public func requestOptional<T: Decodable & Sendable>(
        _ info: OperationInfo,
        method: String,
        path: String,
        body: (any Encodable & Sendable)? = nil,
        contentType: String? = nil,
        retryConfig: RetryConfig? = nil,
        requestOptions: RequestOptions = .init()
    ) async throws -> T? {
        let startTime = CFAbsoluteTimeGetCurrent()

        safeInvokeHooks { $0.onOperationStart(info) }

        do {
            let bodyData: Data?
            if contentType != nil {
                bodyData = body as? Data
            } else {
                bodyData = try body.map { try Self.encoder.encode($0) }
            }
            let url = accountClient.baseURL + path

            let (data, response) = try await send(
                info, method: method, url: url, body: bodyData, contentType: contentType,
                retryConfig: retryConfig, requestOptions: requestOptions)

            let durationMs = millisSince(startTime)

            let decoded: T? = response.statusCode == 204 ? nil : try Self.decoder.decode(T.self, from: data)
            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs)) }
            return decoded
        } catch {
            let durationMs = millisSince(startTime)
            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs, error: error)) }
            throw error
        }
    }

    /// Executes an API request that returns no response body (e.g., DELETE, PUT status changes).
    ///
    /// - Parameters:
    ///   - info: Operation metadata for hooks.
    ///   - method: HTTP method.
    ///   - path: URL path relative to the base.
    ///   - body: Optional encodable request body.
    ///   - retryConfig: Optional per-operation retry configuration.
    ///   - requestOptions: The call's per-call options, carried to the
    ///     transport on every request the call makes.
    public func requestVoid(
        _ info: OperationInfo,
        method: String,
        path: String,
        body: (any Encodable & Sendable)? = nil,
        contentType: String? = nil,
        retryConfig: RetryConfig? = nil,
        requestOptions: RequestOptions = .init()
    ) async throws {
        let startTime = CFAbsoluteTimeGetCurrent()

        safeInvokeHooks { $0.onOperationStart(info) }

        do {
            let bodyData: Data?
            if contentType != nil {
                bodyData = body as? Data
            } else {
                bodyData = try body.map { try Self.encoder.encode($0) }
            }
            let url = accountClient.baseURL + path

            let (data, _) = try await send(
                info, method: method, url: url, body: bodyData, contentType: contentType,
                retryConfig: retryConfig, requestOptions: requestOptions)

            let durationMs = millisSince(startTime)

            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs)) }
        } catch {
            let durationMs = millisSince(startTime)
            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs, error: error)) }
            throw error
        }
    }

    /// Executes a paginated API request, automatically following Link headers.
    ///
    /// Returns a `ListResult<T>` conforming to `RandomAccessCollection`.
    ///
    /// - Parameters:
    ///   - info: Operation metadata for hooks.
    ///   - path: URL path relative to the base.
    ///   - queryItems: Optional query parameters.
    ///   - paginationOpts: Optional pagination control.
    ///   - retryConfig: Optional per-operation retry configuration.
    ///   - requestOptions: The call's per-call options, carried to the
    ///     transport on every request the call makes.
    /// - Returns: A `ListResult` containing all items across pages.
    public func requestPaginated<T: Decodable & Sendable>(
        _ info: OperationInfo,
        path: String,
        queryItems: [URLQueryItem]? = nil,
        paginationOpts: PaginationOptions? = nil,
        retryConfig: RetryConfig? = nil,
        requestOptions: RequestOptions = .init()
    ) async throws -> ListResult<T> {
        let startTime = CFAbsoluteTimeGetCurrent()

        safeInvokeHooks { $0.onOperationStart(info) }

        do {
            let urlString = firstPageURL(path, queryItems: queryItems)
            let (data, response) = try await getPage(info, url: urlString, retryConfig: retryConfig, requestOptions: requestOptions)

            let firstPageItems = try Self.decoder.decode([T].self, from: data)
            let maxItems = paginationOpts?.maxItems

            // If maxItems is set and first page satisfies it, return early
            if let maxItems, maxItems > 0, firstPageItems.count >= maxItems {
                let hasMore = firstPageItems.count > maxItems
                    || parseNextLink(response.value(forHTTPHeaderField: "Link")) != nil
                let durationMs = millisSince(startTime)
                safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs)) }
                return ListResult(
                    Array(firstPageItems.prefix(maxItems)),
                    meta: ListMeta(truncated: hasMore)
                )
            }

            // Follow pagination
            let (allItems, truncated) = try await followPagination(
                info,
                initialURL: urlString,
                initialResponse: response,
                firstPageItems: firstPageItems,
                maxItems: maxItems,
                requestOptions: requestOptions
            )

            let durationMs = millisSince(startTime)
            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs)) }
            return ListResult(allItems, meta: ListMeta(truncated: truncated))
        } catch {
            let durationMs = millisSince(startTime)
            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs, error: error)) }
            throw error
        }
    }

    // MARK: - Single-Page Reads

    /// Reads exactly one page of a link-paginated list ("Single-page reads" in
    /// the README) and returns its items with the continuation for the page
    /// after it.
    ///
    /// The walk (`requestPaginated`) and this read build the first request
    /// with the same `firstPageURL` and send it through the same `getPage`,
    /// and both resolve and origin-check `Link: rel="next"` with
    /// `nextPageURL`, so the two cannot disagree about what the next page is.
    /// This one never follows the link: it resolves it eagerly and hands it
    /// back as `Page.next`, refusing a cross-origin target with the same error
    /// the walk raises rather than producing a continuation that names another
    /// origin.
    ///
    /// - Parameters:
    ///   - info: Operation metadata for hooks (named as the walking operation).
    ///   - path: URL path relative to the base.
    ///   - queryItems: Query parameters for the first page. Ignored when
    ///     `continuation` is given: the continuation carries its own query.
    ///   - requiredQueryParams: The names of the walk's required query
    ///     parameters. Without a continuation, each must appear in
    ///     `queryItems` or the read fails with `.usage` before any request;
    ///     with one they are ignored like every other query parameter.
    ///   - continuation: A `Page.next` from an earlier read. Nil or empty reads
    ///     the first page. Must be an absolute URL on the configured base URL's
    ///     origin whose path is the one `path` builds, or the read fails with
    ///     `.usage` before any request is sent.
    ///   - retryConfig: Optional per-operation retry configuration.
    ///   - requestOptions: The call's per-call options, carried to the
    ///     transport on every request the call makes.
    /// - Returns: The page's items, its continuation and `X-Total-Count`.
    public func requestPage<T: Decodable & Sendable>(
        _ info: OperationInfo,
        path: String,
        queryItems: [URLQueryItem]? = nil,
        requiredQueryParams: [String] = [],
        continuation: String? = nil,
        retryConfig: RetryConfig? = nil,
        requestOptions: RequestOptions = .init()
    ) async throws -> Page<T> {
        let startTime = CFAbsoluteTimeGetCurrent()

        safeInvokeHooks { $0.onOperationStart(info) }

        do {
            let url: String
            if let continuation, !continuation.isEmpty {
                url = try continuationURL(continuation, firstURL: firstPageURL(path, queryItems: nil))
            } else {
                let given = Set((queryItems ?? []).map(\.name))
                if let missing = requiredQueryParams.first(where: { !given.contains($0) }) {
                    throw FizzyError.usage(
                        message: "Missing required query parameter `\(missing)`",
                        hint: "Pass `\(missing)` to read the first page, or a continuation to read a later one.")
                }
                url = firstPageURL(path, queryItems: queryItems)
            }
            let (data, response) = try await getPage(info, url: url, retryConfig: retryConfig, requestOptions: requestOptions)
            let items = try Self.decoder.decode([T].self, from: data)
            let page = Page(
                items,
                next: try nextPageURL(after: response, requestURL: url),
                totalCount: parseTotalCountIfPresent(response.value(forHTTPHeaderField: "X-Total-Count")))
            let durationMs = millisSince(startTime)
            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs)) }
            return page
        } catch {
            let durationMs = millisSince(startTime)
            safeInvokeHooks { $0.onOperationEnd(info, result: OperationResult(durationMs: durationMs, error: error)) }
            throw error
        }
    }

    /// Validates a caller-held continuation before anything is sent.
    ///
    /// A persisted continuation is input whoever can write the caller's storage
    /// controls, so it must be absolute (a relative one cannot be checked
    /// against an origin, and is refused rather than resolved against anything)
    /// and on the configured base URL's origin. Deliberately stricter than the
    /// transport's own guard, which waves any localhost URL through.
    ///
    /// Its path must also be `firstURL`'s, the first request this call's path
    /// parameters build (README, Single-page reads, step 2c), so a
    /// continuation saved from another operation, list or account is refused
    /// rather than read as this call's page. Both paths are read as the
    /// request reads its URL (`URL(string:)`), percent-encoding kept, and an
    /// unparseable side refuses.
    private func continuationURL(_ continuation: String, firstURL: String) throws -> String {
        // No message echoes the continuation: a stored URL may carry a token
        // into logs. The cross-origin refusal names its origin only.
        guard let url = URL(string: continuation),
              let scheme = url.scheme, !scheme.isEmpty,
              let host = url.host, !host.isEmpty
        else {
            throw FizzyError.usage(
                message: "Page continuation must be an absolute URL",
                hint: "Pass the `next` string of a page this operation returned.")
        }
        try Self.refuseUserinfo(continuation, "Page continuation")
        guard isSameOrigin(continuation, accountClient.baseURL) else {
            let origin = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
            throw FizzyError.usage(
                message: "Page continuation points to a different origin than the configured base URL: \(origin)",
                hint: "Pass the `next` string of a page this operation returned.")
        }
        // The refusal names this call's path only: the continuation's own path
        // may carry a token as well as its query can.
        let expected = Self.percentEncodedPath(firstURL)
        guard let expected, Self.percentEncodedPath(continuation) == expected else {
            throw FizzyError.usage(
                message: "Page continuation is not for this call's path: \(expected ?? "(unparseable)")",
                hint: "Pass a continuation back with the path parameters (account, board, column) that produced it.")
        }
        return continuation
    }

    /// A URL's path as the request's own parser reports it, percent-encoding
    /// kept and query and fragment aside; nil when it does not parse.
    private static func percentEncodedPath(_ urlString: String) -> String? {
        URL(string: urlString).flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath
        }
    }

    // MARK: - Pagination

    /// The URL of a list operation's first page: the base-relative path plus
    /// the operation's query. Shared by the walk and the page read, so both
    /// send the same first request.
    private func firstPageURL(_ path: String, queryItems: [URLQueryItem]?) -> String {
        var urlString = accountClient.baseURL + path
        if let queryItems, !queryItems.isEmpty {
            var components = URLComponents(string: urlString)
            components?.queryItems = queryItems
            urlString = components?.string ?? urlString
        }
        return urlString
    }

    /// One GET through the operation's ordinary request path (authentication,
    /// request hooks, the operation's retry policy) with the non-2xx mapping
    /// applied. Shared by the walk's first page and every page read.
    private func getPage(
        _ info: OperationInfo, url: String, retryConfig: RetryConfig?, requestOptions: RequestOptions
    ) async throws -> (Data, HTTPURLResponse) {
        try await send(
            info, method: "GET", url: url, body: nil, contentType: nil,
            retryConfig: retryConfig, requestOptions: requestOptions)
    }

    /// One operation request through the client's executor (the app's, or
    /// the default stack), with the non-2xx mapping applied.
    ///
    /// A keyed create (README "Idempotency keys"): a refusal whose outcome is
    /// unknown is `OutcomeUnknownError`, carrying the key as sent; a 400
    /// `idempotency_unsupported` to a key the SDK minted is resent once
    /// without it, never retried (a caller's key fails as any 400).
    private func send(
        _ info: OperationInfo, method: String, url: String, body: Data?, contentType: String?,
        retryConfig: RetryConfig?, requestOptions: RequestOptions, keyless: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        let httpClient = accountClient.httpClient
        let request = try httpClient.makeRequest(
            info, method: method, url: url,
            body: body.map { RequestBody.data($0, contentType: contentType ?? "application/json") },
            idempotent: Metadata.isIdempotent(for: info.operation),
            requestOptions: requestOptions, kind: .operation(retryConfig: retryConfig), keyless: keyless)
        let (data, response) = try await httpClient.send(request)
        guard response.statusCode >= 200 && response.statusCode < 300 else {
            if request.mintedKey != nil, response.statusCode == 400,
               IdempotencyKey.errorCode(data) == IdempotencyKey.unsupported {
                let once = RetryConfig(
                    maxAttempts: 1, baseDelayMs: retryConfig?.baseDelayMs ?? RetryConfig.default.baseDelayMs,
                    backoff: retryConfig?.backoff ?? RetryConfig.default.backoff, retryOn: [])
                return try await send(
                    info, method: method, url: url, body: body, contentType: contentType,
                    retryConfig: once, requestOptions: requestOptions, keyless: true)
            }
            throw Self.failure(data, response, request)
        }
        return (data, response)
    }

    /// The error for a non-2xx response to an operation's request: a keyed
    /// create's refusal whose outcome is unknown, else `httpError`'s mapping.
    static func failure(_ data: Data, _ response: HTTPURLResponse, _ request: ExecutorRequest) -> any Error {
        if request.keyedCreate, let key = request.header(IdempotencyKey.headerName),
           let unknown = IdempotencyKey.outcomeUnknown(
               status: response.statusCode, data: data, key: key,
               requestId: response.value(forHTTPHeaderField: "X-Request-Id")) {
            return unknown
        }
        return httpError(data, response, request)
    }

    /// The absolute URL of the page after `response`, or nil on the last page.
    ///
    /// The `rel="next"` target is resolved against the URL the response
    /// answered (after any redirect, falling back to `requestURL`) and must
    /// share `requestURL`'s origin, so a Link header can never steer an
    /// authenticated request, or a persisted continuation, to another host.
    /// The walk calls this for a link it is about to follow; a page read calls
    /// it for every response.
    func nextPageURL(after response: HTTPURLResponse, requestURL: String) throws -> String? {
        guard let rawNextURL = parseNextLink(response.value(forHTTPHeaderField: "Link")) else {
            return nil
        }

        let nextURL = resolveURL(base: response.url?.absoluteString ?? requestURL, target: rawNextURL)

        // Checked on the resolved URL (a relative link inherits the base's
        // userinfo) and before the origin check, whose message quotes it.
        try Self.refuseUserinfo(nextURL, "Pagination Link header")

        // Validate same-origin to prevent SSRF / token leakage
        guard isSameOrigin(nextURL, requestURL) else {
            throw FizzyError.api(
                message: "Pagination Link header points to different origin: \(nextURL)",
                httpStatus: nil, hint: nil, requestId: nil
            )
        }
        return nextURL
    }

    /// Refuses a next link or continuation naming a user or password, as
    /// `usage`, before an executor, the transport or a request hook sees it.
    /// It can pass the origin and path checks, and an app executor's HTTP
    /// stack may turn its userinfo into credentials of its own. The refusal
    /// names the origin only: never the userinfo, path or query.
    private static func refuseUserinfo(_ url: String, _ what: String) throws {
        if carriesUserinfo(url) {
            let origin = URL(string: url).map(HTTPClient.origin(of:)) ?? "(unparseable)"
            throw FizzyError.usage(
                message: "\(what) carries credentials (userinfo), refused: \(origin)",
                hint: "A page URL never carries a user or password; the client authenticates each request.")
        }
    }

    private func followPagination<T: Decodable>(
        _ info: OperationInfo,
        initialURL: String,
        initialResponse: HTTPURLResponse,
        firstPageItems: [T],
        maxItems: Int?,
        requestOptions: RequestOptions
    ) async throws -> (items: [T], truncated: Bool) {
        var allItems = firstPageItems
        var response = initialResponse
        let maxPages = accountClient.maxPages

        for _ in 1..<maxPages {
            guard let nextURL = try nextPageURL(after: response, requestURL: initialURL) else {
                break
            }

            // A follow-up page is the SDK's request, sent once, through the
            // same executor as the first.
            let pageRequest = try accountClient.httpClient.makeRequest(
                info, method: "GET", url: nextURL, idempotent: true,
                requestOptions: requestOptions, kind: .page)
            let (data, nextResponse) = try await accountClient.httpClient.send(pageRequest)

            guard nextResponse.statusCode >= 200 && nextResponse.statusCode < 300 else {
                throw Self.httpError(data, nextResponse, pageRequest)
            }

            let pageItems = try Self.decoder.decode([T].self, from: data)
            allItems.append(contentsOf: pageItems)

            // Check maxItems cap
            if let maxItems, maxItems > 0, allItems.count >= maxItems {
                return (Array(allItems.prefix(maxItems)), true)
            }

            response = nextResponse
        }

        // If we hit the page cap and there's still a next link, results are truncated
        let hasMore = parseNextLink(response.value(forHTTPHeaderField: "Link")) != nil
        return (allItems, hasMore)
    }

    /// The error for a non-2xx response to a request this call made: one
    /// mapping for operations, page reads and every page of a walk, whichever
    /// executor sent it. A 504 is a cache miss when the request carried
    /// `Cache-Control: only-if-cached`, read from its headers only without
    /// `configure` (with it, the default stack has already mapped the 504
    /// from the request as sent).
    static func httpError(_ data: Data, _ response: HTTPURLResponse, _ request: ExecutorRequest) -> FizzyError {
        FizzyError.fromHTTPResponse(
            status: response.statusCode, data: data,
            headers: response.allHeaderFields as? [String: String] ?? [:],
            requestId: response.value(forHTTPHeaderField: "X-Request-Id"),
            onlyIfCached: request.requestOptions.configure == nil && FizzyError.carriesOnlyIfCached(request.headers))
    }

    // MARK: - Shared Coders

    /// Shared JSON decoder configured for the Fizzy API.
    public static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    /// Shared JSON encoder configured for the Fizzy API.
    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()

    // MARK: - Helpers

    private func millisSince(_ startTime: CFAbsoluteTime) -> Int {
        Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
    }

    private func safeInvokeHooks(_ invoke: (any FizzyHooks) -> Void) {
        invoke(accountClient.hooks)
    }
}
