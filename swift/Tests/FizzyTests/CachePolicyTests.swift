import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The SDK-owned cache policy (basecamp-sdk SPEC §13 "Cache Policy and
/// Reactive Reads", §17 "ETag Caching"): `CachePolicy.Key` in the request
/// options, sent as `Cache-Control` when there is no store, and answered by
/// the ETag cache when there is one. Ported from basecamp-sdk's
/// ETagCachePolicyTests, ETagStoreTests, ExecutorTests and
/// PageSiblingOptionsTests, adapted to Fizzy's boards.
@Suite("Cache policy")
struct CachePolicyTests {
    typealias Recorder = RequestOptionsTests.Recorder
    typealias AppExecutor = ExecutorTests.AppExecutor

    static let cacheOnly = RequestOptions().with(CachePolicy.Key.self, .cacheOnly)
    static let networkOnly = RequestOptions().with(CachePolicy.Key.self, .networkOnly)
    static let listURL = "https://app.fizzy.do/999/boards.json"
    static let getBoard = OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false)

    static func board(_ id: String, name: String = "B") -> String {
        #"{"id": "\#(id)", "name": "\#(name)", "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": "https://app.fizzy.do/999/boards/\#(id)"}"#
    }

    static func list(_ ids: [String]) -> Data { Data("[\(ids.map { board($0) }.joined(separator: ","))]".utf8) }

    /// GetBoard with a fast retry policy, as CacheIdentityTests reads it.
    static func get(_ boards: BoardsService, _ options: RequestOptions = .init()) async throws -> Board {
        try await boards.request(
            getBoard, method: "GET", path: "/999/boards/1", retryConfig: RequestOptionsTests.fastRetry,
            requestOptions: options)
    }

    static func expectCacheMiss(_ label: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected cacheMiss: \(label)")
        } catch let error as FizzyError {
            guard case .cacheMiss = error else { Issue.record("expected cacheMiss, got \(error): \(label)"); return }
            #expect(!error.isRetryable)
        } catch {
            Issue.record("expected cacheMiss, got \(error): \(label)")
        }
    }

    /// Answers board 1 with 200 and ETag "v1", or 304 to a request carrying it.
    static func revalidating(_ status: @escaping @Sendable () -> Int = { 200 }) -> Recorder {
        Recorder { _, request in
            let code = status()
            if code != 200 { return RequestOptionsTests.ok(Data("{}".utf8), status: code) }
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" {
                return RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": "\"v1\""])
            }
            return RequestOptionsTests.ok(headers: ["ETag": "\"v1\""])
        }
    }

    /// A two-page board list: page 1 links to page 2 and carries
    /// X-Total-Count 2. Page 2 carries an ETag only when `pageTwoETag`. A
    /// request whose If-None-Match matches is answered 304.
    static func twoPageList(pageTwoETag: Bool = true) -> Recorder {
        Recorder { _, request in
            let isPageTwo = request.url?.query?.contains("page=2") == true
            let etag = isPageTwo ? "\"p2\"" : "\"p1\""
            if request.value(forHTTPHeaderField: "If-None-Match") == etag {
                return RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": etag])
            }
            if isPageTwo {
                return RequestOptionsTests.ok(Self.list(["2"]), headers: pageTwoETag ? ["ETag": etag] : [:])
            }
            return RequestOptionsTests.ok(Self.list(["1"]), headers: [
                "ETag": etag, "X-Total-Count": "2", "Link": "<\(Self.listURL)?page=2>; rel=\"next\"",
            ])
        }
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Int
        init(_ value: Int) { _value = value }
        var value: Int {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    // MARK: - No store: the policy in HTTP's terms

    @Test("Without a store the policy is Cache-Control on GETs only, before the caller's")
    func withoutAStoreThePolicyIsCacheControlOnGets() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok(RequestOptionsTests.boardList) }
        let boards = RequestOptionsTests.client(t).boards

        _ = try await boards.list(accountId: "999", requestOptions: Self.networkOnly)
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
        #expect(t.sent.last?.options?[CachePolicy.Key.self] == .networkOnly, "the transport receives the key")

        _ = try await boards.list(accountId: "999", requestOptions: Self.cacheOnly)
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "Cache-Control") == "only-if-cached")

        _ = try await boards.list(
            accountId: "999",
            requestOptions: RequestOptions(headers: ["Cache-Control": "max-age=0"]).with(CachePolicy.Key.self, .cacheOnly))
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "Cache-Control") == "max-age=0",
                "a caller Cache-Control replaces the policy's")

        _ = try await boards.list(accountId: "999", requestOptions: RequestOptions().with(CachePolicy.Key.self, .default))
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "Cache-Control") == nil)

        let posts = Recorder { _, _ in RequestOptionsTests.ok(status: 201) }
        _ = try await RequestOptionsTests.client(posts).boards.create(
            accountId: "999", req: CreateBoardRequest(name: "New"), requestOptions: Self.cacheOnly)
        #expect(posts.sent.count == 1, "a write under cacheOnly is sent")
        #expect(posts.sent.last?.request.value(forHTTPHeaderField: "Cache-Control") == nil)
    }

    @Test("Without a store every page of a walk carries the policy")
    func withoutAStoreEveryPageCarriesThePolicy() async throws {
        let t = Self.twoPageList(pageTwoETag: false)
        let result = try await RequestOptionsTests.client(t).boards.list(accountId: "999", requestOptions: Self.networkOnly)
        #expect(result.count == 2)
        #expect(t.sent.map { $0.request.value(forHTTPHeaderField: "Cache-Control") } == ["no-cache", "no-cache"])
        #expect(t.sent.map { $0.options?[CachePolicy.Key.self] } == [.networkOnly, .networkOnly])
    }

    @Test("Without a store a cache-only 504 is a cache miss, sent once")
    func withoutAStoreACacheOnly504IsACacheMiss() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data("{}".utf8), status: 504) }
        let retries504 = RetryConfig(maxAttempts: 3, baseDelayMs: 1, backoff: .constant, retryOn: [504])
        await Self.expectCacheMiss("504") {
            _ = try await RequestOptionsTests.client(t).boards.request(
                Self.getBoard, method: "GET", path: "/999/boards/1", retryConfig: retries504,
                requestOptions: Self.cacheOnly) as Board
        }
        #expect(t.sent.count == 1)
    }

    // MARK: - An app executor

    @Test("An app executor receives the policy on GETs, and default on writes")
    func anAppExecutorReceivesThePolicy() async throws {
        let app = AppExecutor { _, request in
            request.method == "POST" ? ExecutorTests.ok(status: 201)
                : request.url.query?.contains("page=2") == true ? ExecutorTests.ok(RequestOptionsTests.boardList)
                : ExecutorTests.ok(RequestOptionsTests.boardList, headers: ["Link": "<\(Self.listURL)?page=2>; rel=\"next\""])
        }
        let client = try ExecutorTests.client(app)

        _ = try await client.boards.list(accountId: "999", requestOptions: Self.cacheOnly)
        #expect(app.requests.map { $0.requestOptions[CachePolicy.Key.self] } == [.cacheOnly, .cacheOnly])
        #expect(app.requests.map { $0.headers["Cache-Control"] } == ["only-if-cached", "only-if-cached"],
                "the walk's next page carries the call's policy")

        _ = try await client.boards.create(
            accountId: "999", req: CreateBoardRequest(name: "New"), requestOptions: Self.cacheOnly)
        let post = try #require(app.requests.last)
        #expect(post.method == "POST")
        #expect(post.requestOptions[CachePolicy.Key.self] == .default, "the policy is a GET's")
        #expect(post.headers["Cache-Control"] == nil)

        _ = try await client.boards.listPage(accountId: "999", requestOptions: Self.networkOnly)
        #expect(app.requests.last?.requestOptions[CachePolicy.Key.self] == .networkOnly)
        #expect(app.requests.last?.headers["Cache-Control"] == "no-cache", "a page read carries the policy")
    }

    @Test("An executor's cannotLoadFromNetwork is a cache miss under cacheOnly, whatever the caller's Cache-Control")
    func anExecutorsRefusalIsACacheMissUnderCacheOnly() async throws {
        let app = AppExecutor { _, _ in throw URLError(.cannotLoadFromNetwork) }
        let options = RequestOptions(headers: ["Cache-Control": "max-stale"]).with(CachePolicy.Key.self, .cacheOnly)
        await Self.expectCacheMiss("executor refusal") {
            _ = try await ExecutorTests.client(app).boards.get(accountId: "999", boardId: "1", requestOptions: options)
        }
        #expect(app.requests.first?.headers["Cache-Control"] == "max-stale")
    }

    // MARK: - With the store

    @Test("cacheOnly is answered from the store with nothing sent, and misses when nothing is stored", arguments: [false, true])
    func cacheOnlyIsAnsweredFromTheStore(viaDefaultExecutor: Bool) async throws {
        let t = Self.revalidating()
        let token = CacheIdentityTests.Switchable("token-a")
        let boards = try CacheIdentityTests.boards(token, t, viaDefaultExecutor: viaDefaultExecutor)

        await Self.expectCacheMiss("nothing stored") { _ = try await Self.get(boards, Self.cacheOnly) }
        #expect(t.sent.isEmpty, "a miss sends nothing")

        _ = try await Self.get(boards)
        let hit = try await Self.get(boards, Self.cacheOnly)
        #expect(hit.id == "1")
        #expect(t.sent.count == 1, "a hit sends nothing")
    }

    @Test("networkOnly goes to the origin with the validator and no-cache; a 304 confirms the entry")
    func networkOnlyRevalidates() async throws {
        let version = Box(1)
        let t = Recorder { _, request in
            let etag = "\"v\(version.value)\""
            if request.value(forHTTPHeaderField: "If-None-Match") == etag {
                return RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": etag])
            }
            return RequestOptionsTests.ok(Data(Self.board("1", name: "v\(version.value)").utf8), headers: ["ETag": etag])
        }
        let boards = RequestOptionsTests.client(t, enableCache: true).boards
        _ = try await Self.get(boards)

        let confirmed = try await Self.get(boards, Self.networkOnly)
        #expect(confirmed.name == "v1", "the 304 is answered from the store")
        #expect(t.sent[1].request.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
        #expect(t.sent[1].request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")

        version.value = 2
        #expect(try await Self.get(boards, Self.networkOnly).name == "v2")
        #expect(try await Self.get(boards, Self.cacheOnly).name == "v2", "what came back was stored")
        #expect(t.sent.count == 3)
    }

    @Test("A cache-only read never serves another identity's entry")
    func aCacheOnlyReadNeverServesAnotherIdentitysEntry() async throws {
        let token = CacheIdentityTests.Switchable("token-a")
        let t = Self.revalidating()
        let boards = try CacheIdentityTests.boards(token, t, viaDefaultExecutor: false)
        _ = try await Self.get(boards)
        #expect(try await Self.get(boards, Self.cacheOnly).id == "1")

        token.set("token-b")
        await Self.expectCacheMiss("another identity") { _ = try await Self.get(boards, Self.cacheOnly) }
        #expect(t.sent.count == 1)
    }

    /// Sets `name: value` from a switchable token: a strategy of the app's own.
    struct HeaderAuth: AuthStrategy {
        let name: String
        let token: CacheIdentityTests.Switchable
        var prefix = ""
        func authenticate(_ request: inout URLRequest) async throws {
            request.setValue(prefix + (try await token.accessToken()), forHTTPHeaderField: name)
        }
    }

    @Test("A credential the strategy sets under any header keys the entry")
    func aCustomCredentialHeaderKeysTheEntry() async throws {
        let token = CacheIdentityTests.Switchable("key-a")
        let t = Self.revalidating()
        let boards = RequestOptionsTests.client(t, auth: HeaderAuth(name: "X-API-Key", token: token), enableCache: true).boards
        _ = try await Self.get(boards)
        #expect(try await Self.get(boards, Self.cacheOnly).id == "1")

        token.set("key-b")
        await Self.expectCacheMiss("another API key") { _ = try await Self.get(boards, Self.cacheOnly) }
        _ = try await Self.get(boards)
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "If-None-Match") == nil,
                "nor is the other key's validator sent")
    }

    @Test("A bearer identity and a cookie identity never share an entry, even on one value")
    func bearerAndCookieNeverShare() {
        // The key is over name and value, so the same credential string under
        // two names gives two keys.
        var bearer = URLRequest(url: URL(string: "https://app.fizzy.do/999/boards/1")!)
        bearer.setValue("same", forHTTPHeaderField: "Authorization")
        var cookie = URLRequest(url: URL(string: "https://app.fizzy.do/999/boards/1")!)
        cookie.setValue("same", forHTTPHeaderField: "Cookie")
        let url = "https://app.fizzy.do/999/boards/1"
        #expect(HTTPClient.cacheKey(url: url, credentialsOf: bearer, authHeaderNames: ["authorization"])
                != HTTPClient.cacheKey(url: url, credentialsOf: cookie, authHeaderNames: ["cookie"]))
        // Both credentials on one request are both in the key.
        var both = bearer
        both.setValue("session_token=a", forHTTPHeaderField: "Cookie")
        var other = bearer
        other.setValue("session_token=b", forHTTPHeaderField: "Cookie")
        #expect(HTTPClient.cacheKey(url: url, credentialsOf: both, authHeaderNames: ["authorization", "cookie"])
                != HTTPClient.cacheKey(url: url, credentialsOf: other, authHeaderNames: ["authorization", "cookie"]))
        // A request with no credential is keyed by its URL alone.
        #expect(HTTPClient.cacheKey(
            url: url, credentialsOf: URLRequest(url: URL(string: url)!), authHeaderNames: []) == url)
    }

    @Test("The store steps aside for a caller header, and a cache-only read then misses with nothing sent")
    func theStoreStepsAsideForACallerHeader() async throws {
        let t = Self.revalidating()
        let boards = RequestOptionsTests.client(t, enableCache: true).boards
        _ = try await Self.get(boards)

        let traced = RequestOptions(headers: ["X-Trace": "1"])
        _ = try await Self.get(boards, traced)
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "If-None-Match") == nil, "no validator")
        await Self.expectCacheMiss("caller header") {
            _ = try await Self.get(boards, traced.with(CachePolicy.Key.self, .cacheOnly))
        }
        await Self.expectCacheMiss("caller conditional header") {
            _ = try await Self.get(
                boards, RequestOptions(headers: ["If-None-Match": "\"v1\""]).with(CachePolicy.Key.self, .cacheOnly))
        }
        #expect(t.sent.count == 2, "the misses sent nothing")
    }

    @Test("The store steps aside for configure, after configure is checked")
    func theStoreStepsAsideForConfigure() async throws {
        let t = Self.revalidating()
        let boards = RequestOptionsTests.client(t, enableCache: true).boards
        _ = try await Self.get(boards)

        var tagged = Self.cacheOnly
        tagged.configure = { $0.setValue("1", forHTTPHeaderField: "X-Tag") }
        await Self.expectCacheMiss("configure") { _ = try await Self.get(boards, tagged) }

        var moved = Self.cacheOnly
        moved.configure = { $0.url = URL(string: "https://evil.example/x") }
        await RequestOptionsTests.expectUsage("configure moving the origin") { _ = try await Self.get(boards, moved) }
        #expect(t.sent.count == 1)
    }

    @Test("A refusal evicts the entry and an outage keeps it")
    func aRefusalEvictsTheEntry() async throws {
        for (status, evicts) in [(401, true), (403, true), (404, true), (410, true), (503, false)] {
            let answer = Box(200)
            let t = Self.revalidating { answer.value }
            let boards = RequestOptionsTests.client(t, enableCache: true).boards
            _ = try await Self.get(boards)
            answer.value = status
            _ = try? await Self.get(boards)

            let hit = (try? await Self.get(boards, Self.cacheOnly)) != nil
            #expect(hit == !evicts, "after \(status)")
        }
    }

    // MARK: - Walks and page reads through the store

    @Test("A cache-only walk is answered from the store, each page with its Link")
    func aCacheOnlyWalkIsAnsweredFromTheStore() async throws {
        let t = Self.twoPageList()
        let boards = RequestOptionsTests.client(t, enableCache: true).boards
        #expect(try await boards.list(accountId: "999").count == 2)
        #expect(t.sent.count == 2)

        let cached = try await boards.list(accountId: "999", requestOptions: Self.cacheOnly)
        #expect(cached.map(\.id) == ["1", "2"])
        #expect(t.sent.count == 2, "both pages from the store, nothing sent")

        let page = try await boards.listPage(accountId: "999", requestOptions: Self.cacheOnly)
        #expect(page.next == "\(Self.listURL)?page=2", "the stored Link resolves the next page")
        #expect(page.totalCount == 2, "and the stored X-Total-Count rides with it")
        let second = try await boards.listPage(accountId: "999", continuation: page.next, requestOptions: Self.cacheOnly)
        #expect(second.items.map(\.id) == ["2"])
        #expect(t.sent.count == 2)
    }

    @Test("A cache-only walk misses on a page not stored, sending nothing")
    func aCacheOnlyWalkMissesOnAPageNotStored() async throws {
        let t = Self.twoPageList(pageTwoETag: false)
        let boards = RequestOptionsTests.client(t, enableCache: true).boards
        _ = try await boards.list(accountId: "999")
        await Self.expectCacheMiss("page 2") { _ = try await boards.list(accountId: "999", requestOptions: Self.cacheOnly) }
        #expect(t.sent.count == 2)
    }

    @Test("A follow-up page is revalidated and answered from the store on a 304", arguments: [false, true])
    func aFollowUpPageIsRevalidated(viaDefaultExecutor: Bool) async throws {
        let t = Self.twoPageList()
        let config = FizzyConfig(enableRetry: true, enableCache: true)
        let boards = viaDefaultExecutor
            ? try FizzyClient(
                executor: DefaultExecutor(accessToken: "test-token", userAgent: "test-suite", config: config, transport: t),
                userAgent: "test-suite").boards
            : RequestOptionsTests.client(t, enableCache: true).boards
        _ = try await boards.list(accountId: "999")

        let again = try await boards.list(accountId: "999")
        #expect(again.map(\.id) == ["1", "2"], "both 304s answered with the stored pages")
        #expect(t.sent.count == 4)
        #expect(t.sent[2].request.value(forHTTPHeaderField: "If-None-Match") == "\"p1\"")
        #expect(t.sent[3].request.value(forHTTPHeaderField: "If-None-Match") == "\"p2\"")

        let cached = try await boards.list(accountId: "999", requestOptions: Self.cacheOnly)
        #expect(cached.map(\.id) == ["1", "2"])
        #expect(t.sent.count == 4)
    }

    @Test("A 304's own Link wins, else the entry's is restored")
    func a304sOwnLinkWins() async throws {
        let n = Box(0)
        let moved = "\(Self.listURL)?page=9"
        let t = Recorder { _, request in
            n.value += 1
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"p1\"" {
                return RequestOptionsTests.ok(
                    Data(), status: 304,
                    headers: n.value == 2 ? ["ETag": "\"p1\""] : ["ETag": "\"p1\"", "Link": "<\(moved)>; rel=\"next\""])
            }
            return RequestOptionsTests.ok(Self.list(["1"]), headers: [
                "ETag": "\"p1\"", "Link": "<\(Self.listURL)?page=2>; rel=\"next\"",
            ])
        }
        let boards = RequestOptionsTests.client(t, enableCache: true).boards
        _ = try await boards.listPage(accountId: "999")
        #expect(try await boards.listPage(accountId: "999").next == "\(Self.listURL)?page=2", "restored from the entry")
        #expect(try await boards.listPage(accountId: "999").next == moved, "the 304's own Link")
        #expect(try await boards.listPage(accountId: "999", requestOptions: Self.cacheOnly).next == moved,
                "and stored back")
    }

    @Test("A cache-only page read with nothing stored misses without a request")
    func aCacheOnlyPageReadMisses() async throws {
        let t = Self.twoPageList()
        let boards = RequestOptionsTests.client(t, enableCache: true).boards
        await Self.expectCacheMiss("page read") { _ = try await boards.listPage(accountId: "999", requestOptions: Self.cacheOnly) }
        #expect(t.sent.isEmpty)
    }

    // MARK: - Cancellation and the default executor's directive

    /// Runs `body` in a task cancelled before it starts its work.
    static func cancelled<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async -> Result<T, any Error> {
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await body()
        }.result
    }

    static func expectCancellation<T>(_ result: Result<T, any Error>, _ label: String) {
        switch result {
        case .success: Issue.record("expected CancellationError, got a result: \(label)")
        case .failure(let error): #expect(error is CancellationError, "got \(error): \(label)")
        }
    }

    @Test("A cancelled cache-only read is a cancellation, not the stored answer or a miss", arguments: [false, true])
    func aCancelledCacheOnlyReadIsACancellation(viaDefaultExecutor: Bool) async throws {
        let t = Self.revalidating()
        let token = CacheIdentityTests.Switchable("token-a")
        let boards = try CacheIdentityTests.boards(token, t, viaDefaultExecutor: viaDefaultExecutor)
        Self.expectCancellation(await Self.cancelled { try await Self.get(boards, Self.cacheOnly) }, "miss")
        _ = try await Self.get(boards)
        Self.expectCancellation(await Self.cancelled { try await Self.get(boards, Self.cacheOnly) }, "hit")
        #expect(t.sent.count == 1)
    }

    @Test("A cancelled cache-only page read, or follow-up page, is a cancellation")
    func aCancelledCacheOnlyPageReadIsACancellation() async throws {
        let t = Self.twoPageList()
        let boards = RequestOptionsTests.client(t, enableCache: true).boards
        Self.expectCancellation(await Self.cancelled {
            try await boards.listPage(accountId: "999", requestOptions: Self.cacheOnly).items.count
        }, "page miss")
        #expect(try await boards.list(accountId: "999").count == 2)
        let next = "\(Self.listURL)?page=2"
        Self.expectCancellation(await Self.cancelled {
            try await boards.listPage(accountId: "999", continuation: next, requestOptions: Self.cacheOnly).items.count
        }, "stored follow-up page")
        Self.expectCancellation(await Self.cancelled {
            try await boards.list(accountId: "999", requestOptions: Self.cacheOnly).count
        }, "stored walk")
        #expect(t.sent.count == 2)
    }

    static func handed(_ options: RequestOptions, headers: [String: String] = [:]) -> ExecutorRequest {
        ExecutorRequest(
            operation: getBoard, method: "GET", url: URL(string: "https://app.fizzy.do/999/boards/1")!,
            headers: ["User-Agent": "test-suite", "Accept": "application/json"].merging(headers) { $1 },
            idempotent: true, requestOptions: options)
    }

    @Test("The default executor sends a handed request's policy when its headers carry no Cache-Control")
    func theDefaultExecutorSendsAHandedRequestsPolicy() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let executor = DefaultExecutor(accessToken: "test-token", userAgent: "test-suite", transport: t)
        _ = try await executor.execute(Self.handed(Self.cacheOnly))
        _ = try await executor.execute(Self.handed(Self.networkOnly))
        _ = try await executor.execute(Self.handed(Self.cacheOnly, headers: ["Cache-Control": "max-age=0"]))
        #expect(t.sent.map { $0.request.value(forHTTPHeaderField: "Cache-Control") }
            == ["only-if-cached", "no-cache", "max-age=0"], "the handed Cache-Control wins")
    }

    @Test("The default executor returns the 504 to only-if-cached, whichever side set the directive")
    func theDefaultExecutorReturnsThe504() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data("{}".utf8), status: 504) }
        let executor = DefaultExecutor(accessToken: "test-token", userAgent: "test-suite", transport: t)
        let fromPolicy = try await executor.execute(Self.handed(Self.cacheOnly))
        let fromHeader = try await executor.execute(Self.handed(.init(), headers: ["Cache-Control": "only-if-cached"]))
        #expect(fromPolicy.status == 504, "the caller that built the request classifies it")
        #expect(fromHeader.status == 504)
        let sent: [String?] = t.sent.map { $0.request.value(forHTTPHeaderField: "Cache-Control") }
        #expect(sent == ["only-if-cached", "only-if-cached"])
    }

    @Test("A cache-only hit answers at the URL the entry came from")
    func aHitAnswersAtTheEntrysURL() async throws {
        let t = Self.revalidating()
        let client = RequestOptionsTests.client(t, enableCache: true)
        let url = "https://app.fizzy.do/999/boards/1"
        _ = try await client.httpClient.performRequest(method: "GET", url: url)
        let (_, hit) = try await client.httpClient.performRequest(method: "GET", url: url, requestOptions: Self.cacheOnly)
        #expect(hit.url?.absoluteString == url)
        #expect(hit.statusCode == 200)
        #expect(t.sent.count == 1)
    }
}
