import Foundation
import Testing
import Fizzy  // deliberately not @testable: this target sees only the public surface
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The service test doubles as an app's own test target writes them, against
// the public surface alone (basecamp-sdk SPEC §18 "Service Test Doubles"; the
// port of basecamp-sdk's PublicAPIConsumer fakes). Outside the module is the
// only place this can be proved: the protocols, the `FizzyFake` marker, the
// constrained bodies, the conveniences, `NotFakedError` and the result types
// a fake returns all have to be public. FizzyTests imports the module
// @testable, which would hide a missing `public`.

/// App code depends on the protocol; production hands it `client.boards`.
private func boardName(_ boards: any BoardsServiceProtocol) async throws -> String {
    try await boards.get(accountId: "999", boardId: "1").name
}

private struct FakeBoards: BoardsServiceProtocol, FizzyFake {
    let board: Board
    func get(accountId: String, boardId: String, requestOptions _: RequestOptions) async throws -> Board { board }
}

/// Answers a walk and a page read with values built outside the module.
private struct FakeCards: CardsServiceProtocol, FizzyFake {
    func list(accountId: String, options: ListCardOptions?, requestOptions _: RequestOptions) async throws -> ListResult<Card> {
        ListResult([], meta: ListMeta(truncated: false))
    }
    func listPage(accountId: String, options: ListPageCardOptions?, continuation: String?, requestOptions _: RequestOptions) async throws -> Page<Card> {
        Page([], next: nil, totalCount: nil)
    }
}

/// One canned board for every request, recording the paths it was asked for.
private final class OneBoard: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var _paths: [String] = []
    var paths: [String] { lock.withLock { _paths } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { _paths.append(request.url!.path) }
        return (boardJSON, HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!)
    }
}

private let boardJSON = Data(#"{"id": "1", "name": "Test Board", "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": "https://fizzy.do/999/boards/1"}"#.utf8)

private func client(_ transport: any Transport) -> FizzyClient {
    FizzyClient(
        auth: BearerAuth(tokenProvider: StaticTokenProvider("test-token")), userAgent: "test-suite",
        transport: transport)
}

@Suite("Service fakes, public surface")
struct PublicServiceFakeTests {
    @Test func aFakeBuiltOutsideTheModuleAnswersAndThrowsNotFaked() async throws {
        let board = try JSONDecoder.fizzyBoard()
        let boards: any BoardsServiceProtocol = FakeBoards(board: board)
        #expect(try await boardName(boards) == "Test Board")
        do {
            _ = try await boards.list(accountId: "999")
            Issue.record("an unfaked method must throw")
        } catch let error as NotFakedError {
            #expect(error.requirement == "list(accountId:options:requestOptions:)")
        }
    }

    @Test func conveniencesReachThroughTheProtocolType() async throws {
        let cards: any CardsServiceProtocol = FakeCards()
        _ = try await cards.list(accountId: "999")
        _ = try await cards.list(accountId: "999", options: ListCardOptions(maxItems: 1))
        let first = try await cards.listPage(accountId: "999")
        _ = try await cards.listPage(accountId: "999", continuation: first.next)
        _ = try await cards.listPage(accountId: "999", options: nil, continuation: nil, requestOptions: .init())
    }

    /// The accessors keep returning the concrete classes, which satisfy the
    /// protocols: the real service is what production hands app code, and it
    /// goes to the wire (none of the `FizzyFake` bodies reach it).
    @Test func theClientsAccessorsSatisfyTheProtocols() async throws {
        let transport = OneBoard()
        let boards: any BoardsServiceProtocol = client(transport).boards
        #expect(try await boardName(boards) == "Test Board")
        #expect(transport.paths == ["/999/boards/1"])
    }
}

private extension JSONDecoder {
    static func fizzyBoard() throws -> Board {
        try BaseService.decoder.decode(Board.self, from: boardJSON)
    }
}
