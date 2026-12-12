import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `cache_miss`: a 504 answering `Cache-Control: only-if-cached` (or
/// URLSession's `cannotLoadFromNetwork` for one) is never retried, whatever
/// the retry set says; and cancellation is terminal, never a retried blip.
@Suite("Cache miss and cancellation in the default stack")
struct CacheMissTests {
    typealias Recorder = RequestOptionsTests.Recorder
    static let retry504 = RetryConfig(maxAttempts: 3, baseDelayMs: 1, backoff: .constant, retryOn: [504])
    static let getBoard = OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false)

    final class RetryCounter: FizzyHooks, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var retries: Int { lock.withLock { n } }
        func onRetry(_ info: RequestInfo, attempt: Int, error: any Error, delaySeconds: TimeInterval) { lock.withLock { n += 1 } }
    }

    static func get(_ t: Recorder, _ options: RequestOptions, hooks: (any FizzyHooks)? = nil) async throws -> Board {
        try await RequestOptionsTests.client(t, hooks: hooks).boards.request(
            getBoard, method: "GET", path: "/999/boards/1", retryConfig: retry504, requestOptions: options)
    }

    @Test func a504ToOnlyIfCachedIsACacheMissSentOnceEvenWhenTheRetrySetHas504() async {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data(), status: 504) }
        do {
            _ = try await Self.get(t, RequestOptions(headers: ["Cache-Control": "only-if-cached"]))
            Issue.record("expected cache_miss")
        } catch let FizzyError.cacheMiss(_, status) {
            #expect(status == 504)
        } catch {
            Issue.record("expected cache_miss, got \(error)")
        }
        #expect(t.sent.count == 1)
    }

    @Test func a504WithoutOnlyIfCachedIsRetriedAsBefore() async {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data(), status: 504) }
        do {
            _ = try await Self.get(t, RequestOptions(headers: ["Cache-Control": "no-cache"]))
            Issue.record("expected api_error")
        } catch let FizzyError.api(_, status, _, _, _) {
            #expect(status == 504)
        } catch {
            Issue.record("expected api_error 504, got \(error)")
        }
        #expect(t.sent.count == 3)
    }

    @Test func theDirectiveIsFoundAmongOthersInAnyCase() async {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data(), status: 504) }
        await #expect(throws: FizzyError.self) {
            _ = try await Self.get(t, RequestOptions(headers: ["cache-control": "max-age=0, Only-If-Cached"]))
        }
        #expect(t.sent.count == 1)
        #expect(FizzyError.directivesIncludeOnlyIfCached(" no-store ,only-if-cached"))
        #expect(!FizzyError.directivesIncludeOnlyIfCached("only-if-cached-ish"))
        #expect(!FizzyError.directivesIncludeOnlyIfCached(nil))
    }

    @Test func onlyIfCachedSetByConfigureCountsAsSent() async {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data(), status: 504) }
        let options = RequestOptions { $0.setValue("only-if-cached", forHTTPHeaderField: "Cache-Control") }
        do {
            _ = try await Self.get(t, options)
            Issue.record("expected cache_miss")
        } catch FizzyError.cacheMiss {
        } catch {
            Issue.record("expected cache_miss, got \(error)")
        }
        #expect(t.sent.count == 1)
    }

    @Test func urlSessionsCacheLoadRefusalIsACacheMissWithNoStatus() async {
        let t = Recorder { _, _ in throw URLError(.cannotLoadFromNetwork) }
        do {
            _ = try await Self.get(t, RequestOptions(headers: ["Cache-Control": "only-if-cached"]))
            Issue.record("expected cache_miss")
        } catch let FizzyError.cacheMiss(_, status) {
            #expect(status == nil)
        } catch {
            Issue.record("expected cache_miss, got \(error)")
        }
        #expect(t.sent.count == 1)
    }

    @Test func aWalksLaterPageMissIsACacheMiss() async {
        let t = Recorder { n, _ in
            n == 1
                ? RequestOptionsTests.ok(RequestOptionsTests.boardList,
                    headers: ["Link": "<https://app.fizzy.do/999/boards.json?page=2>; rel=\"next\""])
                : RequestOptionsTests.ok(Data(), status: 504)
        }
        do {
            _ = try await RequestOptionsTests.client(t).boards.list(
                accountId: "999", requestOptions: RequestOptions(headers: ["Cache-Control": "only-if-cached"]))
            Issue.record("expected cache_miss")
        } catch let FizzyError.cacheMiss(_, status) {
            #expect(status == 504)
        } catch {
            Issue.record("expected cache_miss, got \(error)")
        }
        #expect(t.sent.count == 2)
    }

    @Test func cacheMissIsNotRetryableAndHasItsOwnExitCode() {
        let miss = FizzyError.cacheMiss(message: FizzyError.cacheMissMessage(httpStatus: 504), httpStatus: 504)
        #expect(!miss.isRetryable)
        #expect(miss.httpStatusCode == 504)
        #expect(miss.exitCode == 11)
        #expect(FizzyError.cacheMiss(message: "m", httpStatus: nil).httpStatusCode == nil)
        #expect(miss.hint != nil)
    }

    @Test(arguments: [URLError(.cancelled) as any Error, CancellationError() as any Error])
    func cancellationIsTerminalAndNeverRetried(_ thrown: any Error) async {
        let t = Recorder { _, _ in throw thrown }
        let hooks = RetryCounter()
        do {
            _ = try await Self.get(t, RequestOptions(), hooks: hooks)
            Issue.record("expected cancellation")
        } catch is CancellationError {
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
        #expect(t.sent.count == 1)
        #expect(hooks.retries == 0)
    }
}
