import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Fizzy
@testable import FizzySDKCore

/// `FizzyConfig/timeoutInterval` bounds each attempt of an API request as a
/// whole, as the other SDKs' request timeout does, not only the time between
/// two bytes: an answer that keeps a byte trickling in is cut off at the
/// deadline as a timeout. A send that is not the SDK's API request (an
/// upload's storage PUT over a `URLSessionTransport`) keeps URLSession's idle
/// timer alone.
@Suite("Request deadline", .timeLimit(.minutes(1)))
struct RequestDeadlineTests {
    static let pins = OperationInfo(service: "Pins", operation: "ListPins", resourceType: "pin", isMutation: false)

    /// A server whose answer declares 40 bytes and sends one every quarter
    /// second: never idle for a second, done in ten.
    static func dripping() throws -> RawServer {
        try RawServer { connection, _, server in
            guard RawServer.take(connection, server) else { return }
            RawServer.send(connection, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 40\r\n\r\n")
            for _ in 0..<40 where !server.isStopped {
                Thread.sleep(forTimeInterval: 0.25)
                RawServer.send(connection, " ")
            }
        }
    }

    @Test("an answer trickling in faster than the idle timer is cut off at the deadline, from the default executor")
    func executorDripTimesOut() async throws {
        let server = try Self.dripping()
        defer { server.stop() }
        let executor = DefaultExecutor(
            tokenProvider: StaticTokenProvider("token"), userAgent: "deadline/1.0",
            config: FizzyConfig(timeoutInterval: 2))
        let request = ExecutorRequest(
            operation: Self.pins, method: "GET", url: URL(string: server.origin + "/999/pins")!, idempotent: true,
            retryPolicy: RetryConfig(maxAttempts: 1, baseDelayMs: 1, backoff: .constant, retryOn: []))
        let start = Date()
        await #expect(throws: ExecutorError.timedOut) { _ = try await executor.execute(request) }
        #expect(Date().timeIntervalSince(start) < 6, "cut off at the deadline, not when the body ends")
    }

    @Test("an answer trickling in faster than the idle timer is cut off at the deadline, from a client")
    func clientDripTimesOut() async throws {
        let server = try Self.dripping()
        defer { server.stop() }
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("token"), userAgent: "deadline/1.0",
            config: FizzyConfig(baseURL: server.origin, enableRetry: false, timeoutInterval: 2))
        let start = Date()
        do {
            _ = try await client.pins.list(accountId: "999")
            Issue.record("expected a timeout")
        } catch let error as FizzyError {
            guard case .network(_, let cause) = error else {
                Issue.record("expected .network, got \(error)")
                return
            }
            #expect(error.isRetryable)
            #expect((cause as? URLError)?.code == .timedOut, "\(String(describing: cause))")
        }
        #expect(Date().timeIntervalSince(start) < 6, "cut off at the deadline, not when the body ends")
    }

    @Test("cancelling the caller's task ends the load at once, as a cancellation")
    func cancelledLoadEnds() async throws {
        let server = try Self.dripping()
        defer { server.stop() }
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("token"), userAgent: "deadline/1.0",
            config: FizzyConfig(baseURL: server.origin, enableRetry: false, timeoutInterval: 30))
        let start = Date()
        let load = Task { try await client.pins.list(accountId: "999") }
        try await Task.sleep(nanoseconds: 500_000_000)
        load.cancel()
        await #expect(throws: CancellationError.self) { _ = try await load.value }
        #expect(Date().timeIntervalSince(start) < 4, "ended when cancelled, not when the body ends")
    }

    @Test("a send that is not an API request, such as a storage PUT, is not cut off at its timeout")
    func storageStyleSendNotCutOff() async throws {
        let server = try Self.dripping()
        defer { server.stop() }
        var request = URLRequest(url: URL(string: server.origin + "/upload")!)
        request.timeoutInterval = 2
        let (data, response) = try await URLSessionTransport().data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(data.count == 40, "the whole slow body")
    }
}
