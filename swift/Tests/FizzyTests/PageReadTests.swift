import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Fizzy
@testable import FizzySDKCore

// "Single-page reads" in the README: the page siblings of the link-paginated
// operations, exercised through boards.listPage (no path parameters past the
// account) and cards.listColumnCardsPage / cards.listPage (filters).

private let origin = "https://fizzy.do"

private func boardJSON(_ id: Int) -> [String: Any] {
    ["id": "\(id)", "name": "Board \(id)", "all_access": true,
     "created_at": "2026-01-01T00:00:00Z", "url": "https://fizzy.do/999/boards/\(id)"]
}

/// A late-bound reference, for a transport closure that calls back into the
/// client it is built into.
private final class Box<T>: @unchecked Sendable {
    var value: T?
}

/// A transport that records every request and answers with a closure.
private final class PageTransport: Transport, @unchecked Sendable {
    typealias Responder = @Sendable (URLRequest, Int) throws -> (Any, Int, [String: String], URL?)
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let responder: Responder
    private let before: (@Sendable (Int) async throws -> Void)?

    /// - Parameter before: awaited with a request's index before it is
    ///   answered, so a test can land another read while this one is in flight.
    init(before: (@Sendable (Int) async throws -> Void)? = nil, _ responder: @escaping Responder) {
        self.before = before
        self.responder = responder
    }

    var requests: [URLRequest] { lock.withLock { _requests } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let index = lock.withLock {
            _requests.append(request)
            return _requests.count
        }
        try await before?(index)
        let (body, status, headers, answeredURL) = try responder(request, index)
        let data = try JSONSerialization.data(withJSONObject: body)
        let response = HTTPURLResponse(
            url: answeredURL ?? request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: headers)!
        return (data, response)
    }
}

private func ok(_ body: Any, headers: [String: String] = [:]) -> (Any, Int, [String: String], URL?) {
    (body, 200, headers, nil)
}

private final class OperationRecorder: FizzyHooks, @unchecked Sendable {
    private let lock = NSLock()
    private var _started: [String] = []
    private var _ended: [String] = []
    private var _failed: [String] = []
    private var _requests = 0

    var started: [String] { lock.withLock { _started } }
    var ended: [String] { lock.withLock { _ended } }
    var failed: [String] { lock.withLock { _failed } }
    var requestStarts: Int { lock.withLock { _requests } }

    func onOperationStart(_ info: OperationInfo) {
        lock.withLock { _started.append(info.operation) }
    }

    func onOperationEnd(_ info: OperationInfo, result: OperationResult) {
        lock.withLock {
            _ended.append(info.operation)
            if result.error != nil { _failed.append(info.operation) }
        }
    }

    func onRequestStart(_ info: RequestInfo) {
        lock.withLock { _requests += 1 }
    }

    func onRequestEnd(_ info: RequestInfo, result: RequestResult) {}
    func onRetry(_ info: RequestInfo, attempt: Int, error: any Error, delaySeconds: TimeInterval) {}
}

private func makeClient(
    _ transport: PageTransport, hooks: (any FizzyHooks)? = nil, enableRetry: Bool = false,
    enableCache: Bool = false, baseURL: String = origin
) -> FizzyClient {
    FizzyClient(
        tokenProvider: StaticTokenProvider("test-token"),
        userAgent: "test/1.0",
        config: FizzyConfig(baseURL: baseURL, enableRetry: enableRetry, enableCache: enableCache),
        hooks: hooks,
        transport: transport
    )
}

private func expectUsage(
    _ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation
) async {
    do {
        try await body()
        Issue.record("expected a usage error", sourceLocation: sourceLocation)
    } catch let error as FizzyError {
        guard case .usage = error else {
            Issue.record("expected .usage, got \(error)", sourceLocation: sourceLocation)
            return
        }
    } catch {
        Issue.record("expected FizzyError.usage, got \(error)", sourceLocation: sourceLocation)
    }
}

@Suite("Single-page reads")
struct PageReadTests {
    @Test("First page: items, resolved next, nil totalCount, one request")
    func firstPage() async throws {
        let transport = PageTransport { _, _ in
            ok([boardJSON(1), boardJSON(2)], headers: ["Link": "</999/boards.json?page=2>; rel=\"next\""])
        }
        let page = try await makeClient(transport).boards.listPage(accountId: "999")

        #expect(transport.requests.count == 1, "a page read never follows the Link")
        #expect(transport.requests[0].url?.absoluteString == "\(origin)/999/boards.json")
        #expect(page.items.map(\.id) == ["1", "2"])
        #expect(page.count == 2, "Page is a collection over its items")
        #expect(page.next == "\(origin)/999/boards.json?page=2")
        #expect(page.hasNext)
        #expect(page.totalCount == nil, "Fizzy sends no X-Total-Count")
    }

    @Test("X-Total-Count is reported when present")
    func totalCountPresent() async throws {
        let transport = PageTransport { _, _ in ok([boardJSON(1)], headers: ["X-Total-Count": "42"]) }
        let page = try await makeClient(transport).boards.listPage(accountId: "999")
        #expect(page.totalCount == 42)
        #expect(transport.requests.count == 1)
    }

    @Test("X-Total-Count must be a non-negative decimal integer")
    func totalCountParsing() {
        #expect(parseTotalCountIfPresent(nil) == nil)
        #expect(parseTotalCountIfPresent("") == nil)
        #expect(parseTotalCountIfPresent("0") == 0)
        #expect(parseTotalCountIfPresent(" 42 ") == 42)
        #expect(parseTotalCountIfPresent("-1") == nil)
        #expect(parseTotalCountIfPresent("+5") == nil)
        #expect(parseTotalCountIfPresent("4.2") == nil)
        #expect(parseTotalCountIfPresent("42abc") == nil)
        #expect(parseTotalCountIfPresent("99999999999999999999999") == nil)
    }

    @Test("Last page has no next")
    func lastPage() async throws {
        let transport = PageTransport { _, _ in ok([boardJSON(1)]) }
        let page = try await makeClient(transport).boards.listPage(accountId: "999")
        #expect(page.next == nil)
        #expect(!page.hasNext)
        #expect(page.totalCount == nil)
        #expect(transport.requests.count == 1)
    }

    @Test("Path parameters and filters build the walk's first request")
    func firstRequestFromParams() async throws {
        let transport = PageTransport { _, _ in ok([] as [Any]) }
        let client = makeClient(transport)

        _ = try await client.cards.listColumnCardsPage(accountId: "999", boardId: "b1", columnId: "c1")
        _ = try await client.cards.listPage(accountId: "999", options: ListPageCardOptions(sortedBy: "newest"))

        #expect(transport.requests.count == 2)
        #expect(transport.requests[0].url?.absoluteString == "\(origin)/999/boards/b1/columns/c1/cards.json")
        #expect(transport.requests[1].url?.absoluteString == "\(origin)/999/cards.json?sorted_by=newest")
    }

    @Test("Following a continuation sends exactly one request to that URL, filters ignored")
    func followContinuation() async throws {
        let continuation = "\(origin)/999/cards.json?page=2&sorted_by=oldest"
        let transport = PageTransport { _, _ in ok([] as [Any]) }

        let page = try await makeClient(transport).cards.listPage(
            accountId: "999", options: ListPageCardOptions(sortedBy: "newest"), continuation: continuation)

        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].url?.absoluteString == continuation)
        #expect(transport.requests[0].httpMethod == "GET")
        #expect(transport.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        #expect(page.next == nil)
    }

    @Test("A continuation for another path is refused before any request (step 2c)")
    func anotherPathRefused() async {
        let transport = PageTransport { _, _ in ok([] as [Any]) }
        let client = makeClient(transport)

        // Another column, another board, another operation, another account,
        // and a path that only extends this call's.
        for continuation in [
            "\(origin)/999/boards/b1/columns/c2/cards.json?page=2",
            "\(origin)/999/boards/b2/columns/c1/cards.json?page=2",
            "\(origin)/999/cards.json?page=2",
            "\(origin)/1000/boards/b1/columns/c1/cards.json?page=2",
            "\(origin)/999/boards/b1/columns/c1/cards.json/x?page=2",
        ] {
            await expectUsage {
                _ = try await client.cards.listColumnCardsPage(
                    accountId: "999", boardId: "b1", columnId: "c1", continuation: continuation)
            }
        }
        await expectUsage {
            _ = try await client.boards.listPage(accountId: "999", continuation: "\(origin)/1000/boards.json?page=2")
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("The comparison keeps percent-encoding: an encoded path is not its decoded twin")
    func encodedPathCompared() async {
        let transport = PageTransport { _, _ in ok([] as [Any]) }
        let client = makeClient(transport)
        await expectUsage {
            _ = try await client.cards.listColumnCardsPage(
                accountId: "999", boardId: "b1", columnId: "c1",
                continuation: "\(origin)/999/boards/%62%31/columns/c1/cards.json?page=2")
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("A continuation on the path the call's own parameters build is followed")
    func matchingPathFollowed() async throws {
        let continuation = "\(origin)/999/boards/b1/columns/c1/cards.json?page=3"
        let transport = PageTransport { _, _ in ok([] as [Any]) }
        _ = try await makeClient(transport).cards.listColumnCardsPage(
            accountId: "999", boardId: "b1", columnId: "c1", continuation: continuation)
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].url?.absoluteString == continuation)
    }

    @Test("A base URL with a path prefix and trailing slash follows its own continuation")
    func basePathPrefix() async throws {
        let transport = PageTransport { request, _ in
            request.url?.query == "page=2"
                ? ok([boardJSON(2)])
                : ok([boardJSON(1)], headers: ["Link": "</api/999/boards.json?page=2>; rel=\"next\""])
        }
        let boards = makeClient(transport, baseURL: "\(origin)/api/").boards

        let first = try await boards.listPage(accountId: "999")
        #expect(transport.requests[0].url?.absoluteString == "\(origin)/api/999/boards.json")
        let next = try #require(first.next)
        #expect(next == "\(origin)/api/999/boards.json?page=2")
        let second = try await boards.listPage(accountId: "999", continuation: next)
        #expect(second.items.map(\.id) == ["2"])
        #expect(transport.requests.count == 2)
        #expect(transport.requests[1].url?.absoluteString == next)

        // The same path without the prefix is not this client's.
        await expectUsage {
            _ = try await boards.listPage(accountId: "999", continuation: "\(origin)/999/boards.json?page=2")
        }
        #expect(transport.requests.count == 2)
    }

    @Test("A search page read resumes from a continuation without q")
    func searchContinuationWithoutQuery() async throws {
        let continuation = "\(origin)/999/search.json?q=bug&page=2"
        let transport = PageTransport { _, _ in ok([] as [Any]) }
        _ = try await makeClient(transport).cards.searchPage(accountId: "999", continuation: continuation)
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].url?.absoluteString == continuation)
    }

    @Test("A search page read with neither q nor a continuation is refused before any request")
    func searchWithoutQueryOrContinuation() async throws {
        let transport = PageTransport { _, _ in ok([] as [Any]) }
        let cards = makeClient(transport).cards
        await expectUsage { _ = try await cards.searchPage(accountId: "999") }
        await expectUsage { _ = try await cards.searchPage(accountId: "999", continuation: "") }
        #expect(transport.requests.isEmpty)

        _ = try await cards.searchPage(accountId: "999", q: "bug")
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].url?.absoluteString == "\(origin)/999/search.json?q=bug")
    }

    @Test("A continuation round-trips as a plain string")
    func roundTrip() async throws {
        let transport = PageTransport { request, _ in
            request.url?.query == "page=2"
                ? ok([boardJSON(2)])
                : ok([boardJSON(1)], headers: ["Link": "<\(origin)/999/boards.json?page=2>; rel=\"next\""])
        }
        let client = makeClient(transport)

        let first = try await client.boards.listPage(accountId: "999")
        let persisted: String = try #require(first.next)
        let second = try await client.boards.listPage(accountId: "999", continuation: String(persisted))

        #expect(second.items.map(\.id) == ["2"])
        #expect(!second.hasNext)
        #expect(transport.requests.count == 2)
        #expect(transport.requests[1].url?.absoluteString == "\(origin)/999/boards.json?page=2")
    }

    @Test("An empty continuation reads the first page")
    func emptyContinuation() async throws {
        let transport = PageTransport { _, _ in ok([boardJSON(1)]) }
        let page = try await makeClient(transport).boards.listPage(accountId: "999", continuation: "")
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].url?.absoluteString == "\(origin)/999/boards.json")
        #expect(page.items.count == 1)
    }

    @Test("The next link resolves against the URL that answered")
    func resolvesAgainstAnsweredURL() async throws {
        let transport = PageTransport { _, _ in
            ([boardJSON(1)], 200, ["Link": "<boards.json?page=2>; rel=\"next\""],
             URL(string: "\(origin)/moved/boards.json"))
        }
        let page = try await makeClient(transport).boards.listPage(accountId: "999")
        #expect(page.next == "\(origin)/moved/boards.json?page=2")
    }

    @Test("A relative link on a response redirected off-origin is refused")
    func redirectedOffOrigin() async throws {
        // URLSession follows redirects, so the answering URL can be on another
        // origin than the request. The relative target resolves against it,
        // but the origin check compares with the request's URL, so the
        // off-origin next is refused rather than handed out as a continuation.
        let transport = PageTransport { _, _ in
            ([boardJSON(1)], 200, ["Link": "<boards.json?page=2>; rel=\"next\""],
             URL(string: "https://evil.example.com/999/boards.json"))
        }
        do {
            _ = try await makeClient(transport).boards.listPage(accountId: "999")
            Issue.record("an off-origin next must not become a continuation")
        } catch let error as FizzyError {
            guard case .api(let message, _, _, _, _) = error else {
                Issue.record("expected .api, got \(error)")
                return
            }
            #expect(message.hasPrefix("Pagination Link header points to different origin"))
        }
        #expect(transport.requests.count == 1)
    }

    @Test("A cross-origin next link is refused as the walk refuses it")
    func crossOriginLink() async throws {
        let transport = PageTransport { _, _ in
            ok([boardJSON(1)], headers: ["Link": "<https://evil.example.com/999/boards.json?page=2>; rel=\"next\""])
        }
        let client = makeClient(transport)

        var pageError: FizzyError?
        do {
            _ = try await client.boards.listPage(accountId: "999")
        } catch let error as FizzyError {
            pageError = error
        }
        #expect(transport.requests.count == 1)

        var walkError: FizzyError?
        do {
            _ = try await client.boards.list(accountId: "999")
        } catch let error as FizzyError {
            walkError = error
        }
        #expect(transport.requests.count == 2, "the walk refuses the link too, without following it")

        guard case .api(let pageMessage, _, _, _, _)? = pageError,
              case .api(let walkMessage, _, _, _, _)? = walkError
        else {
            Issue.record("expected .api from both, got \(String(describing: pageError)) and \(String(describing: walkError))")
            return
        }
        #expect(pageMessage.hasPrefix("Pagination Link header points to different origin"))
        #expect(pageMessage == walkMessage)
    }

    @Test("Cross-origin continuations are refused with a usage error before any request")
    func crossOriginContinuation() async {
        let transport = PageTransport { _, _ in ok([boardJSON(1)]) }
        let boards = makeClient(transport).boards

        await expectUsage {
            _ = try await boards.listPage(accountId: "999", continuation: "https://evil.example.com/999/boards.json?page=2")
        }
        // Another port, or another scheme, on the same host is another origin.
        await expectUsage {
            _ = try await boards.listPage(accountId: "999", continuation: "https://fizzy.do:8443/999/boards.json?page=2")
        }
        await expectUsage {
            _ = try await boards.listPage(accountId: "999", continuation: "http://fizzy.do/999/boards.json?page=2")
        }
        // And localhost, which the transport's own guard would wave through.
        await expectUsage {
            _ = try await boards.listPage(accountId: "999", continuation: "http://localhost:1/999/boards.json?page=2")
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("Refusal messages never echo the continuation, which may carry a token")
    func refusalsDoNotEchoContinuation() async {
        let transport = PageTransport { _, _ in ok([boardJSON(1)]) }
        let boards = makeClient(transport).boards
        let secret = "s3cr3t-token-marker"
        let continuations = [
            "/999/boards.json?page=2&token=\(secret)",
            // Same origin, another path: the step 2c refusal must not echo it.
            "\(origin)/999/\(secret)/boards.json?page=2&token=\(secret)",
            "boards.json?token=\(secret)",
            "https://evil.example.com/999/\(secret)/boards.json?page=2&token=\(secret)",
            "https://user:\(secret)@evil.example.com/999/boards.json?page=2",
            "https://fizzy.do:8443/999/boards.json?token=\(secret)",
        ]
        for continuation in continuations {
            do {
                _ = try await boards.listPage(accountId: "999", continuation: continuation)
                Issue.record("expected a usage error for \(continuation)")
            } catch let error as FizzyError {
                guard case .usage = error else {
                    Issue.record("expected .usage, got \(error)")
                    continue
                }
                for text in [error.message, error.hint ?? "", "\(error)", error.localizedDescription] {
                    #expect(!text.contains(secret), "\(text)")
                    #expect(!text.contains(continuation), "\(text)")
                }
            } catch {
                Issue.record("expected FizzyError.usage, got \(error)")
            }
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("A cached 304 keeps the cached page's Link and X-Total-Count")
    func notModifiedKeepsPageHeaders() async throws {
        let transport = PageTransport { _, index in
            if index == 1 {
                return ok([boardJSON(1)], headers: [
                    "ETag": "\"v1\"", "Link": "</999/boards.json?page=2>; rel=\"next\"", "X-Total-Count": "42",
                ])
            }
            return ([Any](), 304, ["ETag": "\"v1\""], nil)
        }
        let boards = makeClient(transport, enableCache: true).boards

        let first = try await boards.listPage(accountId: "999")
        let second = try await boards.listPage(accountId: "999")

        #expect(transport.requests.count == 2)
        #expect(transport.requests[1].value(forHTTPHeaderField: "If-None-Match") == "\"v1\"",
                "the second read must be answered from the cache")
        #expect(second.items.map(\.id) == ["1"])
        #expect(first.next == "\(origin)/999/boards.json?page=2")
        #expect(second.next == first.next)
        #expect(second.totalCount == 42)
    }

    @Test("A 304's own Link and X-Total-Count win over the cached ones")
    func notModifiedOwnHeadersWin() async throws {
        let transport = PageTransport { _, index in
            if index == 1 {
                return ok([boardJSON(1)], headers: [
                    "ETag": "\"v1\"", "Link": "</999/boards.json?page=2>; rel=\"next\"", "X-Total-Count": "42",
                ])
            }
            return ([Any](), 304, [
                "ETag": "\"v1\"", "link": "</999/boards.json?page=3>; rel=\"next\"", "x-total-count": "7",
            ], nil)
        }
        let boards = makeClient(transport, enableCache: true).boards

        _ = try await boards.listPage(accountId: "999")
        let second = try await boards.listPage(accountId: "999")

        #expect(transport.requests[1].value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
        #expect(second.items.map(\.id) == ["1"])
        #expect(second.next == "\(origin)/999/boards.json?page=3")
        #expect(second.totalCount == 7)
    }

    @Test("A 304's Link is stored back: a later bare 304 restores the latest continuation")
    func notModifiedStoresMergedHeadersBack() async throws {
        let transport = PageTransport { _, index in
            switch index {
            case 1:
                return ok([boardJSON(1)], headers: [
                    "ETag": "\"v1\"", "Link": "</999/boards.json?page=2>; rel=\"next\"", "X-Total-Count": "42",
                ])
            case 2:
                return ([Any](), 304, [
                    "ETag": "\"v2\"", "Link": "</999/boards.json?page=3>; rel=\"next\"",
                ], nil)
            default:
                return ([Any](), 304, [:], nil)
            }
        }
        let boards = makeClient(transport, enableCache: true).boards

        _ = try await boards.listPage(accountId: "999")
        let second = try await boards.listPage(accountId: "999")
        let third = try await boards.listPage(accountId: "999")

        #expect(second.next == "\(origin)/999/boards.json?page=3")
        #expect(transport.requests[2].value(forHTTPHeaderField: "If-None-Match") == "\"v2\"",
                "the 304's ETag is stored back with its headers")
        #expect(third.items.map(\.id) == ["1"])
        #expect(third.next == "\(origin)/999/boards.json?page=3")
        #expect(third.totalCount == 42)
    }

    /// Request A revalidates v1; B's whole read stores a newer entry while A's
    /// 304 is in flight. A answers from the entry it revalidated (v1's body and
    /// Link, with its own X-Total-Count), and its merge must not replace B's:
    /// the next read revalidates B's entry and reads B's body.
    @Test("A delayed 304 keeps a newer entry stored meanwhile", arguments: [("\"v2\"", 2), ("\"v1\"", 1)])
    func notModifiedKeepsNewerEntry(bETag: String, bBoard: Int) async throws {
        let client = Box<FizzyClient>()
        let transport = PageTransport(before: { index in
            if index == 2 {
                _ = try await client.value!.boards.listPage(accountId: "999")
            }
        }) { _, index in
            switch index {
            case 1:
                return ok([boardJSON(1)], headers: [
                    "ETag": "\"v1\"", "Link": "</999/boards.json?page=2>; rel=\"next\"", "X-Total-Count": "7",
                ])
            case 2:
                return ([Any](), 304, ["X-Total-Count": "8"], nil)
            case 3:
                return ok([boardJSON(bBoard)], headers: [
                    "ETag": bETag, "Link": "</999/boards.json?page=5>; rel=\"next\"", "X-Total-Count": "9",
                ])
            default:
                return ([Any](), 304, [:], nil)
            }
        }
        client.value = makeClient(transport, enableCache: true)
        let boards = client.value!.boards

        _ = try await boards.listPage(accountId: "999")
        let a = try await boards.listPage(accountId: "999")
        let c = try await boards.listPage(accountId: "999")

        #expect(transport.requests[1].value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
        #expect(a.items.map(\.id) == ["1"])
        #expect(a.next == "\(origin)/999/boards.json?page=2")
        #expect(a.totalCount == 8)
        #expect(transport.requests[3].value(forHTTPHeaderField: "If-None-Match") == bETag,
                "the next read revalidates the entry B stored")
        #expect(c.items.map(\.id) == ["\(bBoard)"])
        #expect(c.next == "\(origin)/999/boards.json?page=5")
        #expect(c.totalCount == 9)
    }

    @Test("Relative continuations are refused with a usage error before any request")
    func relativeContinuation() async {
        let transport = PageTransport { _, _ in ok([boardJSON(1)]) }
        let boards = makeClient(transport).boards

        await expectUsage {
            _ = try await boards.listPage(accountId: "999", continuation: "/999/boards.json?page=2")
        }
        await expectUsage {
            _ = try await boards.listPage(accountId: "999", continuation: "boards.json?page=2")
        }
        await expectUsage {
            _ = try await boards.listPage(accountId: "999", continuation: "//evil.example.com/999/boards.json")
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("Hooks see the walking operation; a refused continuation is reported as failed")
    func hooks() async throws {
        let hooks = OperationRecorder()
        let transport = PageTransport { _, _ in ok([boardJSON(1)]) }
        let boards = makeClient(transport, hooks: hooks).boards

        _ = try await boards.listPage(accountId: "999")
        _ = try? await boards.listPage(accountId: "999", continuation: "/999/boards.json?page=2")

        #expect(hooks.started == ["ListBoards", "ListBoards"])
        #expect(hooks.ended == ["ListBoards", "ListBoards"])
        #expect(hooks.failed == ["ListBoards"])
        #expect(hooks.requestStarts == 1)
    }

    @Test("A continuation is retried under the GET's retry policy")
    func continuationRetried() async throws {
        let transport = PageTransport { _, index in
            index == 1
                ? (["error": "busy"], 503, ["Retry-After": "0"], nil)
                : ok([boardJSON(2)])
        }
        let page = try await makeClient(transport, enableRetry: true).boards.listPage(
            accountId: "999", continuation: "\(origin)/999/boards.json?page=2")

        #expect(page.items.map(\.id) == ["2"])
        #expect(transport.requests.count == 2, "one 503, one retry")
    }

    @Test("An HTTP error maps as the walk maps it")
    func httpError() async {
        let transport = PageTransport { _, _ in (["error": "not found"], 404, [:], nil) }
        do {
            _ = try await makeClient(transport).boards.listPage(accountId: "999")
            Issue.record("expected a 404 to throw")
        } catch let error as FizzyError {
            #expect(error.httpStatusCode == 404)
        } catch {
            Issue.record("expected FizzyError, got \(error)")
        }
    }

    @Test("The walk still follows a same-origin Link through the shared resolution")
    func walkUnchanged() async throws {
        let transport = PageTransport { _, index in
            index == 1
                ? ok([boardJSON(1)], headers: ["Link": "</999/boards.json?page=2>; rel=\"next\""])
                : ok([boardJSON(2)])
        }
        let result = try await makeClient(transport).boards.list(accountId: "999")
        #expect(result.map(\.id) == ["1", "2"])
        #expect(transport.requests.count == 2)
        #expect(transport.requests[1].url?.absoluteString == "\(origin)/999/boards.json?page=2")
    }

    @Test("Page is an immutable collection value")
    func pageValue() {
        let page = Page([1, 2, 3], next: "\(origin)/999/boards.json?page=2", totalCount: nil)
        #expect(page.map { $0 * 2 } == [2, 4, 6])
        #expect(page[1] == 2)
        #expect(page.hasNext)
        #expect(page == Page([1, 2, 3], next: page.next, totalCount: nil))
        #expect(!Page<Int>([], next: nil, totalCount: 0).hasNext)
        #expect(Page<Int>([], next: "\(origin)/x", totalCount: nil).hasNext, "hasNext does not depend on item count")
    }
}
