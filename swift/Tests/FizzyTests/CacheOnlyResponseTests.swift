import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The default executor hands back the origin's actual answer to a cache-only
/// read (status, headers, body, final URL), not a blank 504, so an app that
/// wraps it keeps the cache's diagnostics. The SDK still reads that 504 as
/// `cacheMiss` and never retries it, whatever the retry policy says.
///
/// The transports here are scripted: on Darwin, URLSession answers a request
/// carrying `Cache-Control: only-if-cached` from its own cache, and with
/// nothing stored fails it locally (`cannotLoadFromNetwork`) before anything
/// reaches a socket, so a real listener never sees the read. These stand in
/// for an HTTP stack that sends the directive and follows redirects.
@Suite("Default executor cache-only 504")
struct CacheOnlyResponseTests {
    typealias Recorder = RequestOptionsTests.Recorder

    static let onlyIfCached = ["Cache-Control": "only-if-cached"]
    static let diagnostic = "edge-miss; key=synthetic"
    static let missBody = Data(#"{"error":"nothing stored for this request"}"#.utf8)
    static let missHeaders = ["Content-Type": "application/json", "X-Cache-Diagnostic": diagnostic]
    static let target = URL(string: "https://app.fizzy.do/999/elsewhere.json")!
    static let retries504 = RetryConfig(maxAttempts: 3, baseDelayMs: 1, backoff: .constant, retryOn: [504])

    /// An HTTP stack that follows a same-origin redirect itself: each send is
    /// two hops, the request as given and the same request at the target,
    /// whose answer is a diagnostic 504.
    final class FollowingStack: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var _hops: [URLRequest] = []
        private var _sends = 0
        var hops: [URLRequest] { lock.withLock { _hops } }
        var sends: Int { lock.withLock { _sends } }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            var moved = request
            moved.url = CacheOnlyResponseTests.target
            lock.withLock { _sends += 1; _hops += [request, moved] }
            let response = HTTPURLResponse(
                url: CacheOnlyResponseTests.target, statusCode: 504, httpVersion: "HTTP/1.1",
                headerFields: CacheOnlyResponseTests.missHeaders)!
            return (CacheOnlyResponseTests.missBody, response)
        }
    }

    static func header(_ name: String, in headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    @Test("A cache-only 504 behind a same-origin redirect comes back as it was, sent once")
    func theActual504ComesBack() async throws {
        let stack = FollowingStack()
        let executor = DefaultExecutor(accessToken: "secret", userAgent: "test-suite", transport: stack)
        let response = try await executor.execute(ExecutorRequest(
            operation: RedirectTests.listBoards, method: "GET", url: URL(string: "https://app.fizzy.do/999/boards.json")!,
            headers: Self.onlyIfCached, idempotent: true, retryPolicy: Self.retries504))
        #expect(stack.sends == 1, "the 504 is not retried, though the policy retries 504")
        #expect(stack.hops.count == 2)
        #expect(stack.hops.allSatisfy { $0.value(forHTTPHeaderField: "Cache-Control") == "only-if-cached" })
        #expect(response.status == 504)
        #expect(response.url == Self.target, "the final URL, not the first")
        #expect(Self.header("X-Cache-Diagnostic", in: response.headers) == Self.diagnostic)
        #expect(response.body == Self.missBody)
    }

    @Test("A client on the wrapped default executor still reads it as a cache miss, unretried")
    func theClientStillMapsItToCacheMiss() async throws {
        let stack = FollowingStack()
        let inner = DefaultExecutor(accessToken: "secret", userAgent: "test-suite", transport: stack)
        let client = try FizzyClient(executor: inner, userAgent: "test-suite")
        do {
            let _: [Board] = try await client.boards.request(
                RedirectTests.listBoards, method: "GET", path: "/999/boards.json",
                retryConfig: Self.retries504, requestOptions: RequestOptions(headers: Self.onlyIfCached))
            Issue.record("expected a cache miss")
        } catch let error as FizzyError {
            guard case .cacheMiss(_, let status) = error else {
                Issue.record("expected cacheMiss, got \(error)")
                return
            }
            #expect(status == 504)
            #expect(!error.isRetryable)
        }
        #expect(stack.sends == 1)
    }

    /// Records what the wrapped default executor returned for each request.
    final class Recording: RequestExecutor, @unchecked Sendable {
        let inner: DefaultExecutor
        private let lock = NSLock()
        private var _responses: [ExecutorResponse] = []
        var responses: [ExecutorResponse] { lock.withLock { _responses } }
        init(_ inner: DefaultExecutor) { self.inner = inner }
        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            let response = try await inner.execute(request)
            lock.withLock { _responses.append(response) }
            return response
        }
    }

    @Test("A walk's follow-up page gets the actual 504 too")
    func aFollowUpPageGetsTheActual504() async throws {
        let t = Recorder { _, request in
            request.url?.query == "page=2"
                ? (Self.missBody, 504, Self.missHeaders)
                : RequestOptionsTests.ok(RequestOptionsTests.boardList, headers: ["Link": "</999/boards.json?page=2>; rel=\"next\""])
        }
        let wrapper = Recording(DefaultExecutor(accessToken: "secret", userAgent: "test-suite", transport: t))
        let client = try FizzyClient(executor: wrapper, userAgent: "test-suite")
        do {
            _ = try await client.boards.list(accountId: "999", requestOptions: RequestOptions(headers: Self.onlyIfCached))
            Issue.record("expected a cache miss on page 2")
        } catch FizzyError.cacheMiss(_, let status) {
            #expect(status == 504)
        }
        #expect(t.sent.count == 2)
        #expect(wrapper.responses.count == 2)
        let page2 = try #require(wrapper.responses.last)
        #expect(page2.status == 504)
        #expect(page2.url?.query == "page=2")
        #expect(Self.header("X-Cache-Diagnostic", in: page2.headers) == Self.diagnostic)
        #expect(page2.body == Self.missBody)
    }
}
