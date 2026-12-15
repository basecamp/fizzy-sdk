import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Fizzy
@testable import FizzySDKCore
@testable import FizzyUploads

/// A Retry-After past ``FizzyError/maxRetryAfterWaitSeconds`` is not waited
/// out; one at or under it is, as before. Values too wide to convert saturate.
@Suite("Retry-After ceiling", .timeLimit(.minutes(1)))
struct RetryAfterCeilingTests {
    /// Answers 429 with the given Retry-After first, then 200.
    final class RateLimitedTransport: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let retryAfter: String

        init(retryAfter: String) { self.retryAfter = retryAfter }

        var requestCount: Int { lock.withLock { count } }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let attempt = lock.withLock { count += 1; return count }
            let status = attempt == 1 ? 429 : 200
            var headers = ["Content-Type": "application/json"]
            if attempt == 1 { headers["Retry-After"] = retryAfter }
            let body = attempt == 1 ? Data(#"{"error":"slow down"}"#.utf8) : Data("[]".utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            return (body, response)
        }
    }

    static func client(_ transport: any Transport) -> FizzyClient {
        FizzyClient(
            tokenProvider: StaticTokenProvider("token"), userAgent: "test/1.0",
            config: FizzyConfig(baseURL: "https://app.fizzy.do", enableRetry: true), transport: transport)
    }

    @Test("a GET answered 429 with a Retry-After past the ceiling is sent once and fails fast",
          arguments: [
              ("86400", 86400),
              ("99999999999", FizzyError.maxRetryAfterSeconds),
              ("1234567890123456789012345", FizzyError.maxRetryAfterSeconds),
              ("Fri, 31 Dec 9999 23:59:59 GMT", FizzyError.maxRetryAfterSeconds),
          ])
    func pastCeilingNotWaited(retryAfter: String, reported: Int) async throws {
        let transport = RateLimitedTransport(retryAfter: retryAfter)
        let start = Date()
        do {
            _ = try await Self.client(transport).pins.list(accountId: "999")
            Issue.record("expected a rate-limit error")
        } catch let error as FizzyError {
            guard case .rateLimit(_, let seconds, _, _) = error else {
                Issue.record("expected .rateLimit, got \(error)")
                return
            }
            #expect(seconds == reported, "the error carries the server's Retry-After, saturated")
        }
        #expect(transport.requestCount == 1, "not resent")
        #expect(Date().timeIntervalSince(start) < 5, "no wait")
    }

    @Test("a GET answered 429 with Retry-After 1 waits and is resent")
    func underCeilingWaited() async throws {
        let transport = RateLimitedTransport(retryAfter: "1")
        let start = Date()
        _ = try await Self.client(transport).pins.list(accountId: "999")
        #expect(transport.requestCount == 2)
        #expect(Date().timeIntervalSince(start) >= 0.9, "the Retry-After is waited out")
    }

    @Test("delta-seconds parse without overflow; a sign or garbage is no value")
    func parse() {
        #expect(FizzyError.parseRetryAfter("60") == 60)
        #expect(FizzyError.parseRetryAfter("2147483647") == FizzyError.maxRetryAfterSeconds)
        #expect(FizzyError.parseRetryAfter("2147483648") == FizzyError.maxRetryAfterSeconds)
        #expect(FizzyError.parseRetryAfter("99999999999") == FizzyError.maxRetryAfterSeconds)
        #expect(FizzyError.parseRetryAfter("9223372036854775808") == FizzyError.maxRetryAfterSeconds)
        #expect(FizzyError.parseRetryAfter("1234567890123456789012345") == FizzyError.maxRetryAfterSeconds)
        #expect(FizzyError.parseRetryAfter("0000000000000000000005") == 5)
        #expect(FizzyError.parseRetryAfter("Fri, 31 Dec 9999 23:59:59 GMT") == FizzyError.maxRetryAfterSeconds)
        #expect(FizzyError.parseRetryAfter("Thu, 01 Jan 1970 00:00:00 GMT") == nil)
        #expect(FizzyError.parseRetryAfter("+5") == nil)
        #expect(FizzyError.parseRetryAfter("-5") == nil)
        #expect(FizzyError.parseRetryAfter("5s") == nil)
        #expect(UploadsService.retryAfterSeconds("0") == 0)
        #expect(UploadsService.retryAfterSeconds("99999999999") == FizzyError.maxRetryAfterSeconds)
        #expect(UploadsService.retryAfterSeconds("-5") == nil)
    }

    @Test("a delay converts to nanoseconds without trapping")
    func nanoseconds() {
        #expect(HTTPClient.sleepNanoseconds(1) == 1_000_000_000)
        #expect(HTTPClient.sleepNanoseconds(0) == 0)
        #expect(HTTPClient.sleepNanoseconds(-1) == 0)
        #expect(HTTPClient.sleepNanoseconds(.nan) == 0)
        #expect(HTTPClient.sleepNanoseconds(.infinity) == 0)
        #expect(HTTPClient.sleepNanoseconds(1e300) == UInt64(FizzyError.maxRetryAfterSeconds) * 1_000_000_000)
    }

    @Test("a storage 503 or 429 with a Retry-After past the ceiling is not resent",
          arguments: [503, 429])
    func storagePastCeiling(status: Int) async throws {
        for retryAfter in ["86400", "99999999999", "Fri, 31 Dec 9999 23:59:59 GMT"] {
            let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in
                .status(status, headers: ["Retry-After": retryAfter])
            }
            let start = Date()
            await #expect(throws: FizzyError.self) {
                _ = try await UploadsUploadTests.client(wire, retry: true).uploads.upload(
                    accountId: "999", .data(UploadsUploadTests.hello), filename: "a.txt")
            }
            #expect(wire.puts.count == 1, "\(status) Retry-After \(retryAfter): not resent")
            #expect(Date().timeIntervalSince(start) < 5)
        }
    }

    @Test("a storage 503 with Retry-After 1 waits and is resent")
    func storageUnderCeiling() async throws {
        let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { attempt in
            attempt == 1 ? .status(503, headers: ["Retry-After": "1"]) : .status(204)
        }
        _ = try await UploadsUploadTests.client(wire, retry: true).uploads.upload(
            accountId: "999", .data(UploadsUploadTests.hello), filename: "a.txt")
        #expect(wire.puts.count == 2)
    }
}
