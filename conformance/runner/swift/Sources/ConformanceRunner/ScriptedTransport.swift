import ConformanceSupport
import Fizzy
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The runner's own request-option key for a fixture's `requestOptions.probe`.
enum ProbeKey: RequestOptionKey {
    typealias Value = String
}

extension TestCase {
    /// The SDK request options a case asks for; empty when it declares none.
    var sdkRequestOptions: RequestOptions {
        guard let fixture = requestOptions else { return RequestOptions() }
        var options = RequestOptions(headers: fixture.headers ?? [:])
        if let probe = fixture.probe { options = options.with(ProbeKey.self, probe) }
        // The SDK-owned cache policy, under the SDK's own key. The schema's
        // enum names three values; anything else is the default policy.
        if let policy = fixture.cachePolicy {
            let value: CachePolicy = switch policy {
            case "cache-only": .cacheOnly
            case "network-only": .networkOnly
            default: .default
            }
            options = options.with(CachePolicy.Key.self, value)
        }
        // The freshness mode, under the SDK's own key (README
        // "Read-your-writes tokens"). The schema's enum names three values.
        switch fixture.freshness {
        case "require": options = options.with(FreshnessMode.Key.self, .require)
        case "omit": options = options.with(FreshnessMode.Key.self, .omit)
        case "automatic": options = options.with(FreshnessMode.Key.self, .automatic)
        default: break
        }
        return options
    }
}

/// One outbound request captured by the scripted transport.
struct CapturedRequest: @unchecked Sendable {
    /// The full URLRequest as handed to the transport (headers, body, method).
    let request: URLRequest
    /// Monotonic capture time in milliseconds (DispatchTime, immune to
    /// wall-clock adjustments), for delayBetweenRequests assertions.
    let monotonicMs: UInt64

    var method: String { request.httpMethod?.uppercased() ?? "" }
    /// The path as sent, escapes intact. `URL.path` decodes, so it cannot tell
    /// `/boards/a%2Fb` from `/boards/a/b`.
    var path: String { request.url.map(sentPath) ?? "" }
    /// Path WITH the query string. `path` alone cannot tell `/boards.json`
    /// from `/boards.json?page=2`, so pagination that refetched page 1 would
    /// be answered from the queue with page 2's body and pass.
    var pathAndQuery: String { request.url.map(sentPathAndQuery) ?? "" }
    /// Decoded query items, in wire order.
    var queryItems: [URLQueryItem] {
        request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
    }
    var bodyJSON: JSON? { request.httpBody.flatMap { JSON.parse($0) } }

    /// Case-insensitive request-header lookup.
    func header(_ name: String) -> String? {
        request.value(forHTTPHeaderField: name)
    }
}

/// Transport that answers each request from the fixture's scripted response
/// queue, in order, recording every request it sees.
///
/// This is the SDK's public `Transport` seam — no `@testable` anywhere — so
/// the run exercises `HTTPClient` and `BaseService` exactly as a caller would.
/// The Go, Kotlin and Rust runners do the same through a loopback server or
/// mock engine; nothing here ever dials.
///
/// It serves a second origin too, `foreignOrigin`, which a fixture names with
/// `{{foreignOrigin}}` in a response header. Because the transport answers any
/// URL, that origin is somewhere the SDK really could go if it followed a
/// redirect there: it draws the next response from the same queue, and its
/// requests are recorded apart from the API's, for `foreignRequestCount`.
/// Every other URL is recorded with the API's requests, as it always was:
/// a development host that does not resolve reaches the queue, and a request
/// to another listed development host draws from it and is counted, so a
/// Link the SDK wrongly followed there is a second request, not an error a
/// refusal case would accept anyway. The one URL left unanswered is the base
/// URL's host on another scheme or port (`isBaseHostOffOrigin`): recorded,
/// then failed as a connection the server refused, without consuming the
/// queue, so a positive case pins the origin the SDK dialed.
final class ScriptedTransport: Transport, @unchecked Sendable {
    /// The second origin. A host of its own, so it can never share an origin
    /// with a fixture's base URL.
    static let foreignOrigin = "https://foreign-origin.fizzy-conformance.test"

    private let lock = NSLock()
    private let responses: [MockResponse]
    /// Each response's headers with `{{foreignOrigin}}` resolved.
    private let headers: [[String: String]]
    /// Each response's body with `{{origin}}` and `{{foreignOrigin}}`
    /// resolved in every string value.
    private let bodies: [JSON?]
    /// Every `direct_upload.url` the queue answers with, resolved: where an
    /// upload's storage hop goes (README "Uploads").
    let storageURLs: Set<String>
    private let foreignURL = URL(string: ScriptedTransport.foreignOrigin)!
    /// The origin fixtures write absolute Link targets on when they set no
    /// `baseUrl`.
    static let fixtureOrigin = "https://fizzy.do"
    /// The case's base URL, nil when it does not parse.
    private let baseURL: URL?
    /// When any fixture response carries a Link header the SDK may paginate
    /// past the scripted queue; answer the overflow with an empty terminal page
    /// instead of an error, the rule every other runner applies.
    private let pagesPastTheQueue: Bool
    private var captured: [CapturedRequest] = []
    private var foreignCaptured: [CapturedRequest] = []
    private var served = 0

    /// Throws `UnrecognisedHeaderToken` when a response header carries a
    /// `{{` other than `{{foreignOrigin}}`: a fixture error the case fails on.
    /// `baseURL` is the case's base URL: its origin is what `{{origin}}` in a
    /// mock body names, and its host on another scheme or port goes unanswered.
    ///
    /// `rewritesFixtureOrigin`: the case set no `baseUrl`, so `https://fizzy.do`,
    /// the origin fixtures write their Link targets on, stands for the client's
    /// own base; a Link header's targets on it are answered on the base origin,
    /// the rewrite the Go, Rust and Ruby runners apply to that default.
    init(responses: [MockResponse], baseURL: String, rewritesFixtureOrigin: Bool = false) throws {
        self.responses = responses
        self.baseURL = URL(string: baseURL)
        let origin = originOf(baseURL)
        let bodies = try responses.map { mock in
            try mock.body.map { try resolveBodyTokens($0, origin: origin, foreignOrigin: ScriptedTransport.foreignOrigin) }
        }
        self.bodies = bodies
        self.storageURLs = Set(bodies.compactMap { body -> String? in
            guard case .object(let object)? = body, case .object(let upload)? = object["direct_upload"],
                  case .string(let url)? = upload["url"], !url.isEmpty
            else { return nil }
            return url
        })
        self.pagesPastTheQueue = responses.contains(where: \.hasLinkHeader)
        self.headers = try responses.map { mock in
            try mock.allHeaders.reduce(into: [String: String]()) { resolved, header in
                let value = try resolveHeaderValue(
                    header.value, header: header.key, foreignOrigin: ScriptedTransport.foreignOrigin)
                resolved[header.key] = rewritesFixtureOrigin && header.key.caseInsensitiveCompare("Link") == .orderedSame
                    ? value.replacingOccurrences(of: "<\(ScriptedTransport.fixtureOrigin)/", with: "<\(origin)/")
                    : value
            }
        }
    }

    /// The API origin's requests (everything but the foreign origin's).
    var capturedRequests: [CapturedRequest] {
        lock.withLock { captured }
    }

    /// The foreign origin's requests.
    var foreignRequests: [CapturedRequest] {
        lock.withLock { foreignCaptured }
    }

    /// The fixture index of the last consumed queue entry, or nil when no
    /// entry (or only synthetic overflow pages) served the final request.
    var lastConsumedIndex: Int? {
        lock.withLock {
            let last = served - 1
            return (last >= 0 && last < responses.count) ? last : nil
        }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await serve(request)
    }

    /// An upload's storage hop comes here too, so the queue answers it in
    /// order and it is recorded like any request. Nothing is added to it on
    /// the way: what the SDK hands its storage transport is what's recorded.
    var storageTransport: any Transport { self }

    /// Whether a recorded request is an upload's storage hop: sent to a
    /// `direct_upload.url` the queue answered with.
    func isStorageHop(_ request: CapturedRequest) -> Bool {
        request.request.url.map { storageURLs.contains($0.absoluteString) } ?? false
    }

    /// The probe seam: standing in for an app's transport, it reads the
    /// runner-owned `ProbeKey` value the SDK carried here unread and reflects
    /// it into `X-Conformance-Probe`, so a `headerInjected` assertion at each
    /// index proves the value reached the transport on that request. The SDK
    /// itself never puts the value on the wire.
    func data(for request: URLRequest, requestOptions: RequestOptions) async throws -> (Data, URLResponse) {
        guard let probe = requestOptions[ProbeKey.self] else { return try await serve(request) }
        var probed = request
        probed.setValue(probe, forHTTPHeaderField: "X-Conformance-Probe")
        return try await serve(probed)
    }

    private func serve(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let foreign = request.url.map { sameOrigin($0, foreignURL) } ?? false
        let unanswered = request.url.flatMap { url in baseURL.map { isBaseHostOffOrigin(url, base: $0) } } ?? false
        let index: Int? = try lock.withLock {
            let record = CapturedRequest(
                request: request,
                monotonicMs: DispatchTime.now().uptimeNanoseconds / 1_000_000
            )
            if foreign {
                foreignCaptured.append(record)
            } else {
                captured.append(record)
            }
            if unanswered { throw URLError(.cannotConnectToHost) }
            let i = served
            served += 1
            return i < responses.count ? i : nil
        }

        let url = request.url ?? URL(string: FizzyConfig.defaultBaseURL)!

        guard let index else {
            if pagesPastTheQueue {
                return (
                    Data("[]".utf8),
                    HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"])!
                )
            }
            return (
                Data(#"{"error": "No more mock responses"}"#.utf8),
                HTTPURLResponse(
                    url: url, statusCode: 500, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"])!
            )
        }

        let mock = responses[index]

        // A lost response: the request arrived and the connection went away
        // before any answer, as URLSession reports a reset or EOF on a sent
        // request. Raw, as URLSession throws it, so the SDK classifies it
        // itself: a request that may have been sent, never a status.
        if mock.isNetworkError { throw URLError(.networkConnectionLost) }

        if mock.delayMs > 0 {
            try await Task.sleep(nanoseconds: UInt64(mock.delayMs) * 1_000_000)
        }

        var headerFields = ["Content-Type": "application/json"]
        for (key, value) in headers[index] {
            headerFields[key] = value
        }

        let body: Data
        if let fixtureBody = bodies[index], fixtureBody != .null {
            body = try fixtureBody.serialized()
        } else {
            body = Data()
        }

        // The schema guarantees a status on every entry; the runner backstop
        // re-checks before dispatch.
        let response = HTTPURLResponse(
            url: url, statusCode: mock.status ?? 200,
            httpVersion: "HTTP/1.1", headerFields: headerFields)!
        return (body, response)
    }
}

/// A mock body with `{{origin}}` (the client's base URL origin) and
/// `{{foreignOrigin}}` replaced in every string value. Any other `{{` left in
/// a string is a fixture error the case fails on.
func resolveBodyTokens(_ json: JSON, origin: String, foreignOrigin: String) throws -> JSON {
    switch json {
    case .string(let value):
        let resolved = value
            .replacingOccurrences(of: "{{origin}}", with: origin)
            .replacingOccurrences(of: "{{foreignOrigin}}", with: foreignOrigin)
        if resolved.contains("{{") {
            throw UnrecognisedBodyToken(value: value)
        }
        return .string(resolved)
    case .array(let items):
        return .array(try items.map { try resolveBodyTokens($0, origin: origin, foreignOrigin: foreignOrigin) })
    case .object(let object):
        return .object(try object.mapValues { try resolveBodyTokens($0, origin: origin, foreignOrigin: foreignOrigin) })
    default:
        return json
    }
}

struct UnrecognisedBodyToken: Error, CustomStringConvertible {
    let value: String
    var description: String {
        "mock body string \"\(value)\" carries a {{ token other than {{origin}} or {{foreignOrigin}}"
    }
}

/// A URL's path as it goes over the wire, percent-escapes intact.
func sentPath(_ url: URL) -> String {
    URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? url.path
}

/// `sentPath` with the query string, when there is one.
func sentPathAndQuery(_ url: URL) -> String {
    guard let query = url.query, !query.isEmpty else { return sentPath(url) }
    return "\(sentPath(url))?\(query)"
}
