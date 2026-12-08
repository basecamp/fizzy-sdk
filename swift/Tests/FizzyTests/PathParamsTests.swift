import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Fizzy
@testable import FizzySDKCore

// Path arguments, the account ID among them, are each escaped as exactly one
// path segment, and a value that cannot be one (empty, ".", "..") is refused
// as a usage error before anything is sent.

private let origin = "https://fizzy.do"

/// A transport that records every request and answers with a fixed body.
private final class RecordingTransport: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var _urls: [String] = []
    private let body: Any

    init(body: Any) { self.body = body }

    var urls: [String] { lock.withLock { _urls } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { _urls.append(request.url?.absoluteString ?? "") }
        let data = try JSONSerialization.data(withJSONObject: body)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        return (data, response)
    }
}

private func makeClient(_ transport: RecordingTransport) -> FizzyClient {
    FizzyClient(
        tokenProvider: StaticTokenProvider("test-token"),
        userAgent: "test/1.0",
        config: FizzyConfig(baseURL: origin, enableRetry: false),
        transport: transport
    )
}

private func board() -> [String: Any] {[
    "id": "b1", "name": "B", "all_access": true,
    "created_at": "2026-01-01T00:00:00Z", "url": "https://fizzy.do/999/boards/b1",
]}

@Suite("Path parameters")
struct PathParamsTests {
    @Test("Each argument, the account ID among them, is escaped as one segment")
    func escapesEachArgument() async throws {
        let transport = RecordingTransport(body: board())
        _ = try await makeClient(transport).boards.get(accountId: "9/9 x", boardId: "1/closure?x#y%z w")
        #expect(transport.urls == ["\(origin)/9%2F9%20x/boards/1%2Fclosure%3Fx%23y%25z%20w"])
    }

    @Test("A page read escapes its arguments")
    func pageReadEscapes() async throws {
        let transport = RecordingTransport(body: [] as [Any])
        _ = try await makeClient(transport).cards.listColumnCardsPage(accountId: "999", boardId: "b/1", columnId: "c 1?")
        #expect(transport.urls == ["\(origin)/999/boards/b%2F1/columns/c%201%3F/cards.json"])
    }

    @Test("Everything but unreserved characters is escaped")
    func unreservedOnly() {
        #expect(encodePathSegment("a!b'c(d)e*f-g.h_i~j\u{e9}") == "a%21b%27c%28d%29e%2Af-g.h_i~j%C3%A9")
    }

    @Test("Empty and dot arguments are refused before anything is sent", arguments: ["", ".", ".."])
    func refusesUnsegmentable(_ value: String) async {
        let transport = RecordingTransport(body: board())
        let client = makeClient(transport)
        for call in [
            { _ = try await client.boards.get(accountId: "999", boardId: value) },
            { _ = try await client.boards.get(accountId: value, boardId: "1") },
            { _ = try await client.cards.listColumnCardsPage(accountId: "999", boardId: "b1", columnId: value) },
        ] as [() async throws -> Void] {
            do {
                try await call()
                Issue.record("expected a usage error for \(String(reflecting: value))")
            } catch let error as FizzyError {
                guard case .usage = error else {
                    Issue.record("expected a usage error, got \(error)")
                    continue
                }
            } catch {
                Issue.record("expected a FizzyError, got \(error)")
            }
        }
        #expect(transport.urls.isEmpty)
    }
}
