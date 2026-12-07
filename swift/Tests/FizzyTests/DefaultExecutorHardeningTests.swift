import Foundation
import Testing
@testable import Fizzy
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The default executor handed a request a wrapper built: it authenticates
/// only the API origin, keeps its ETag cache out of a request that carries
/// someone else's credential or validator, keeps the given headers on every
/// attempt, and ends each attempt it starts exactly once.
@Suite("DefaultExecutor hardening")
struct DefaultExecutorHardeningTests {
    typealias Recorder = RequestOptionsTests.Recorder

    static let getBoard = OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false)
    static let listBoards = OperationInfo(service: "Boards", operation: "ListBoards", resourceType: "board", isMutation: false)

    static func request(
        _ url: String, operation: OperationInfo = getBoard, headers: [String: String] = [:],
        retryPolicy: RetryConfig = RetryConfig(maxAttempts: 1, baseDelayMs: 1, backoff: .constant, retryOn: [])
    ) -> ExecutorRequest {
        ExecutorRequest(
            operation: operation, method: "GET", url: URL(string: url)!,
            headers: ["User-Agent": "test-suite", "Accept": "application/json"].merging(headers) { $1 },
            idempotent: true, retryPolicy: retryPolicy)
    }

    final class CountingTokens: TokenProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var calls: Int { lock.withLock { n } }
        func accessToken() async throws -> String { lock.withLock { n += 1 }; return "secret" }
    }

    // MARK: - Credentials go only to the API origin

    @Test(arguments: [
        "https://evil.example/999/boards/1",
        "https://fizzy.do:8443/999/boards/1",
        "https://sub.fizzy.do/999/boards/1",
        "https://evil.example/999/boards/1?signature=s3cr3t",
    ])
    func theDefaultExecutorRefusesARequestOffTheAPIOrigin(url: String) async {
        let tokens = CountingTokens()
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let inner = DefaultExecutor(tokenProvider: tokens, userAgent: "test-suite", transport: t)
        do {
            _ = try await inner.execute(Self.request(url))
            Issue.record("expected usage for \(url)")
        } catch FizzyError.usage(let message, _) {
            #expect(!message.contains("s3cr3t"), "the refusal names the origin, never the query")
            #expect(!message.contains("/999/boards"), "the refusal names the origin, never the path")
        } catch {
            Issue.record("expected usage for \(url), got \(error)")
        }
        #expect(tokens.calls == 0, "no credential fetched for \(url)")
        #expect(t.sent.isEmpty, "nothing sent for \(url)")
    }

    @Test func theDefaultExecutorRefusesAnOffOriginPageRead() async {
        let tokens = CountingTokens()
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let inner = DefaultExecutor(tokenProvider: tokens, userAgent: "test-suite", transport: t)
        await RequestOptionsTests.expectUsage("off-origin page") {
            _ = try await inner.httpClient.perform(ExecutorRequest(
                operation: Self.listBoards, method: "GET", url: URL(string: "https://evil.example/999/boards.json?page=2")!,
                headers: [:], body: nil, idempotent: true, requestOptions: .init(), kind: .page))
        }
        #expect(tokens.calls == 0)
        #expect(t.sent.isEmpty)
    }

    /// Loopback is the one exception, as in the Go, TypeScript, Ruby and Rust
    /// default executors: the shipped conformance suite serves from 127.0.0.1
    /// and runs against an executor configured for the real API.
    @Test(arguments: ["http://127.0.0.1:4321/999/boards/1", "http://localhost:9/999/boards/1", "http://[::1]:80/999/boards/1"])
    func theDefaultExecutorSendsToLoopbackWhateverItsBaseURL(url: String) async throws {
        let tokens = CountingTokens()
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let inner = DefaultExecutor(tokenProvider: tokens, userAgent: "test-suite", transport: t)
        let response = try await inner.execute(Self.request(url))
        #expect(response.status == 200)
        #expect(tokens.calls == 1)
        #expect(t.sent.first?.request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    @Test func theDefaultExecutorSendsToItsOwnOrigin() async throws {
        let tokens = CountingTokens()
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let inner = DefaultExecutor(
            tokenProvider: tokens, userAgent: "test-suite",
            config: FizzyConfig(baseURL: "https://fizzy.example:8443"), transport: t)
        _ = try await inner.execute(Self.request("https://FIZZY.example:8443/999/boards/1"))
        #expect(t.sent.count == 1)
        await RequestOptionsTests.expectUsage("default port off a non-default base") {
            _ = try await inner.execute(Self.request("https://fizzy.example/999/boards/1"))
        }
        #expect(t.sent.count == 1)
    }
}
