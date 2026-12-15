import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Testing
import Fizzy
@testable import FizzySDKCore

/// A response body is read only to the SDK's limits, as Go's SDK reads it: a
/// success body past 50 MB is refused, an error body is read to 1 MB and
/// its prefix mapped. The shipped `URLSessionTransport` stops reading at the
/// limit (against raw sockets on 127.0.0.1 that count what they managed to
/// send); whatever a transport of the app's own hands back is held to the
/// same limits above it.
@Suite("Response limits", .timeLimit(.minutes(1)))
struct ResponseLimitTests {
    static let success = 50 * 1024 * 1024
    static let error = 1024 * 1024
    /// What the socket buffers between the two ends may hold once the client
    /// stops reading: the bytes the server sent past the limit are no more.
    static let slack = 16 * 1024 * 1024

    static let pins = OperationInfo(service: "Pins", operation: "ListPins", resourceType: "pin", isMutation: false)

    static func request(_ url: String, retry: Bool = false) -> ExecutorRequest {
        ExecutorRequest(
            operation: pins, method: "GET", url: URL(string: url)!, idempotent: true,
            retryPolicy: RetryConfig(maxAttempts: retry ? 3 : 1, baseDelayMs: 1, backoff: .constant, retryOn: [503]))
    }

    static func executor(_ transport: (any Transport)? = nil, timeout: TimeInterval = 30) -> DefaultExecutor {
        DefaultExecutor(
            tokenProvider: StaticTokenProvider("token"), userAgent: "limits/1.0",
            config: FizzyConfig(timeoutInterval: timeout), transport: transport)
    }

    /// Sends `count` bytes in 64 KiB chunks, or as many as the peer takes
    /// before it goes; the count sent. Paced at about 50 MB/s, a fast link's
    /// rate: swift-corelibs-foundation hands body chunks to the delegate
    /// through a queue, with no backpressure on the socket, so over an unpaced
    /// loopback it has read on well past the limit before the cancel lands.
    @discardableResult
    static func pour(_ connection: Int32, _ count: Int) -> Int {
        let chunk = [UInt8](repeating: UInt8(ascii: " "), count: 65536)
        var sent = 0
        var paused = 0
        while sent < count {
            if sent - paused >= 1024 * 1024 {
                Thread.sleep(forTimeInterval: 0.02)
                paused = sent
            }
            let size = min(chunk.count, count - sent)
            #if canImport(Darwin)
            let wrote = chunk.withUnsafeBytes { Darwin.send(connection, $0.baseAddress, size, 0) }
            #else
            let wrote = chunk.withUnsafeBytes { Glibc.send(connection, $0.baseAddress, size, Int32(MSG_NOSIGNAL)) }
            #endif
            guard wrote > 0 else { break }
            sent += wrote
        }
        return sent
    }

    /// Blocks until the peer closes the connection (or the server stops).
    static func waitForClose(_ connection: Int32) {
        var buffer = [UInt8](repeating: 0, count: 1024)
        while recv(connection, &buffer, buffer.count, 0) > 0 {}
    }

    /// A server answering every request with `head` and then `length` bytes
    /// of body, counting what it sent.
    static func server(head: String, length: Int, poured: Locked<Int>) throws -> RawServer {
        try RawServer { connection, _, server in
            guard RawServer.take(connection, server) else { return }
            RawServer.send(connection, head)
            poured.set(poured.get() + pour(connection, length))
        }
    }

    static func expectTooLarge(_ error: any Error, sourceLocation: SourceLocation = #_sourceLocation) {
        guard case .api(let message, let status, _, _)? = error as? FizzyError else {
            Issue.record("expected FizzyError.api, got \(error)", sourceLocation: sourceLocation)
            return
        }
        #expect(message.contains("exceeds \(success) byte limit"), "\(message)", sourceLocation: sourceLocation)
        #expect(status == 200, sourceLocation: sourceLocation)
        #expect((error as? FizzyError)?.isRetryable == false, sourceLocation: sourceLocation)
    }

    // MARK: - The shipped transport stops reading

    @Test("a success body past the limit stops the read, fails as api, and is not resent")
    func successPastLimitStopsReading() async throws {
        let poured = Locked(0)
        let server = try Self.server(
            head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n",
            length: 3 * Self.success, poured: poured)
        defer { server.stop() }
        do {
            _ = try await Self.executor().execute(Self.request(server.origin + "/999/pins", retry: true))
            Issue.record("expected the body to be refused")
        } catch {
            Self.expectTooLarge(error)
        }
        #expect(server.connections == 1, "not resent")
        // The server's last send may still be blocked on a full buffer: its
        // count settles once the client has closed the connection.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(poured.get() < Self.success + Self.slack, "read stopped at the limit: \(poured.get()) bytes sent")
    }

    @Test("a declared Content-Length past the limit is refused before the body is read")
    func declaredLengthPastLimitRefused() async throws {
        let server = try RawServer { connection, _, server in
            guard RawServer.take(connection, server) else { return }
            RawServer.send(connection, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(Self.success + 1)\r\n\r\n")
            // A first chunk of the body (Darwin's URLSession holds the answer
            // back until some body arrives), then nothing more: only the
            // declared length can refuse it before a timeout.
            Self.pour(connection, 4096)
            Self.waitForClose(connection)
        }
        defer { server.stop() }
        let start = Date()
        do {
            _ = try await Self.executor(timeout: 10).execute(Self.request(server.origin + "/999/pins"))
            Issue.record("expected the body to be refused")
        } catch {
            Self.expectTooLarge(error)
        }
        #expect(Date().timeIntervalSince(start) < 5, "refused on the header, not after a timeout")
    }

    @Test("a body exactly at the limit is read whole")
    func bodyAtLimitAccepted() async throws {
        let poured = Locked(0)
        let server = try Self.server(
            head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(Self.success)\r\n\r\n",
            length: Self.success, poured: poured)
        defer { server.stop() }
        let answer = try await Self.executor().execute(Self.request(server.origin + "/999/pins"))
        #expect(answer.status == 200)
        #expect(answer.body.count == Self.success)
    }

    @Test("an error body is read to its limit, and the status keeps its mapping")
    func errorBodyStopsAtLimit() async throws {
        let poured = Locked(0)
        let server = try Self.server(
            head: "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n",
            length: 48 * Self.error, poured: poured)
        defer { server.stop() }
        let answer = try await Self.executor().execute(Self.request(server.origin + "/999/pins"))
        #expect(answer.status == 404)
        #expect(answer.body.count == Self.error, "the prefix, \(answer.body.count) bytes")
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(poured.get() < Self.error + Self.slack, "read stopped at the limit: \(poured.get()) bytes sent")

        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("token"), userAgent: "limits/1.0",
            config: FizzyConfig(baseURL: server.origin, enableRetry: false))
        do {
            _ = try await client.pins.list(accountId: "999")
            Issue.record("expected a not-found error")
        } catch let error as FizzyError {
            guard case .notFound = error else {
                Issue.record("expected .notFound, got \(error)")
                return
            }
        }
    }

    @Test("an error body that fills its limit and then stalls ends at the limit")
    func errorBodyFillingLimitThenStallingEnds() async throws {
        let server = try RawServer { connection, _, server in
            guard RawServer.take(connection, server) else { return }
            RawServer.send(connection, "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n")
            RawServer.send(connection, String(Self.error, radix: 16) + "\r\n")
            Self.pour(connection, Self.error)
            RawServer.send(connection, "\r\n")
            Self.waitForClose(connection)
        }
        defer { server.stop() }
        let start = Date()
        let answer = try await Self.executor(timeout: 10).execute(Self.request(server.origin + "/999/pins"))
        #expect(answer.status == 404)
        #expect(answer.body.count == Self.error)
        #expect(Date().timeIntervalSince(start) < 5, "ended at the limit, not at a timeout")
    }

    // MARK: - A bodyless answer's declared length is no body's

    /// A HEAD's Content-Length describes the GET's body, and a 304's the
    /// stored one: neither is refused, however large.
    @Test("a HEAD or a 304 declaring a length past the limit is not refused", arguments: [
        ("HEAD", "200 OK"), ("GET", "304 Not Modified"),
    ])
    func bodylessDeclaredLengthNotRefused(method: String, status: String) async throws {
        let server = try RawServer { connection, _, server in
            guard RawServer.take(connection, server) else { return }
            RawServer.send(connection, "HTTP/1.1 \(status)\r\nContent-Length: \(3 * Self.success)\r\nConnection: close\r\n\r\n")
        }
        defer { server.stop() }
        let request = ExecutorRequest(
            operation: Self.pins, method: method, url: URL(string: server.origin + "/999/pins")!, idempotent: true,
            retryPolicy: RetryConfig(maxAttempts: 1, baseDelayMs: 1, backoff: .constant, retryOn: [503]))
        let answer = try await Self.executor(timeout: 10).execute(request)
        #expect(answer.status == Int(status.prefix(3)))
        #expect(answer.body.isEmpty)
    }

    // MARK: - An app's transport is held to the same limits

    /// Hands back `status` with `body`, counting calls.
    final class Answers: Transport, @unchecked Sendable {
        private let calls = Locked(0)
        let status: Int
        let body: Data
        var count: Int { calls.get() }

        init(status: Int, body: Data) {
            self.status = status
            self.body = body
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            calls.set(calls.get() + 1)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!
            return (body, response)
        }
    }

    static func client(_ transport: Answers) -> FizzyClient {
        FizzyClient(
            tokenProvider: StaticTokenProvider("token"), userAgent: "limits/1.0",
            config: FizzyConfig(baseURL: "https://app.fizzy.do", enableRetry: true), transport: transport)
    }

    @Test("an app transport's success body past the limit is refused, once; one at the limit stands")
    func appTransportSuccessBody() async throws {
        let over = Answers(status: 200, body: Data(count: Self.success + 1))
        do {
            _ = try await Self.executor(over).execute(Self.request("https://app.fizzy.do/999/pins", retry: true))
            Issue.record("expected the body to be refused")
        } catch {
            Self.expectTooLarge(error)
        }
        #expect(over.count == 1, "not resent")

        let at = Answers(status: 200, body: Data(count: Self.success))
        let answer = try await Self.executor(at).execute(Self.request("https://app.fizzy.do/999/pins"))
        #expect(answer.body.count == Self.success)
    }

    @Test("an app transport's error body is cut to its limit, and the status keeps its mapping")
    func appTransportErrorBody() async throws {
        let body = Data(#"{"error":"#.utf8) + Data(repeating: UInt8(ascii: "x"), count: 2 * Self.error)
        let notFound = Answers(status: 404, body: body)
        let answer = try await Self.executor(notFound).execute(Self.request("https://app.fizzy.do/999/pins"))
        #expect(answer.status == 404)
        #expect(answer.body.count == Self.error)

        let invalid = Answers(status: 422, body: body)
        do {
            _ = try await Self.client(invalid).boards.create(accountId: "999", req: CreateBoardRequest(name: "New"))
            Issue.record("expected a validation error")
        } catch let error as FizzyError {
            guard case .validation(_, let status, _, _, let kept) = error else {
                Issue.record("expected .validation, got \(error)")
                return
            }
            #expect(status == 422)
            #expect(kept?.utf8.count == Self.error, "the 422's body is the prefix")
        }
    }

    @Test("a follow-up page past the limit is refused")
    func pagePastLimit() async throws {
        let over = Answers(status: 200, body: Data(count: Self.success + 1))
        do {
            _ = try await Self.client(over).httpClient.fetchPage(url: "https://app.fizzy.do/999/pins?page=2")
            Issue.record("expected the page to be refused")
        } catch {
            Self.expectTooLarge(error)
        }
    }
}
