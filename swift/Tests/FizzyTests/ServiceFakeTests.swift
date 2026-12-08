import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore

// Service test doubles (basecamp-sdk SPEC §18 "Service Test Doubles", ported
// from basecamp-sdk's ServiceFakeTests): every generated service has a
// `<Name>ServiceProtocol` its class conforms to, and a fake that also conforms
// to `FizzyFake` implements only what its test reaches. What only the public
// surface can prove (no @testable) is in FizzyPublicAPITests.

/// App code under test: depends on the protocol, never on the class.
private func boardName(_ boards: any BoardsServiceProtocol, boardId: String) async throws -> String {
    try await boards.get(accountId: "999", boardId: boardId).name
}

/// A recording fake: an actor, since the protocols refine Sendable.
private actor RecordingBoards: BoardsServiceProtocol, FizzyFake {
    private(set) var listed: [Int?] = []
    private(set) var tags: [String?] = []
    func list(accountId: String, options: ListBoardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Board> {
        listed.append(options?.maxItems)
        tags.append(requestOptions.headers["X-Tag"])
        return ListResult([], meta: ListMeta())
    }
    private(set) var paged: [String?] = []
    func listPage(accountId: String, continuation: String?, requestOptions _: RequestOptions) async throws -> Page<Board> {
        paged.append(continuation)
        return Page([], next: "https://fizzy.do/999/boards?page=2", totalCount: nil)
    }
}

/// The fake an app test writes: the one method its test reaches.
private struct FakeBoards: BoardsServiceProtocol, FizzyFake {
    let board: Board
    func get(accountId: String, boardId: String, requestOptions _: RequestOptions) async throws -> Board { board }
}

/// A page sibling whose walk requires a query parameter: `q` is optional on
/// the sibling, and its conveniences pass nil for it.
private actor RecordingSearch: CardsServiceProtocol, FizzyFake {
    private(set) var searched: [String?] = []
    func searchPage(accountId: String, q: String?, continuation: String?, requestOptions _: RequestOptions) async throws -> Page<Card> {
        searched.append(q)
        return Page([], next: nil, totalCount: nil)
    }
}

private let boardJSON = Data(#"{"id": "1", "name": "Test Board", "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": "https://fizzy.do/999/boards/1"}"#.utf8)

private let servicesDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/Fizzy/Generated/Services")

private func generatedServiceFiles() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: servicesDir.path).filter { $0.hasSuffix("Service.swift") }.sorted()
}

@Suite("Service fakes")
struct ServiceFakeTests {
    private func board() throws -> Board {
        try BaseService.decoder.decode(Board.self, from: boardJSON)
    }

    @Test func fakeAnswersTheMethodItImplements() async throws {
        let fake = FakeBoards(board: try board())
        #expect(try await boardName(fake, boardId: "1") == "Test Board")
    }

    @Test func fakeThrowsNotFakedForEveryOtherMethod() async throws {
        let fake: any BoardsServiceProtocol = FakeBoards(board: try board())
        do {
            // The defaulted-argument convenience, as a caller writes it on the class.
            _ = try await fake.list(accountId: "999")
            Issue.record("an unfaked method must throw")
        } catch let error as NotFakedError {
            #expect(error == NotFakedError(
                service: "BoardsService", method: "list", requirement: "list(accountId:options:requestOptions:)"))
            #expect(error.description.hasPrefix("BoardsServiceProtocol.list(accountId:options:requestOptions:) isn't faked."))
            #expect(error.localizedDescription == error.description)
        }
    }

    /// Both call forms on the protocol type reach the fake's one requirement:
    /// the convenience with nil, the full form with what it was given.
    @Test func convenienceAndFullFormReachTheSameRequirement() async throws {
        let fake = RecordingBoards()
        let boards: any BoardsServiceProtocol = fake
        _ = try await boards.list(accountId: "999")
        _ = try await boards.list(accountId: "999", options: ListBoardOptions(maxItems: 2))
        let tagged = RequestOptions(headers: ["X-Tag": "t"])
        _ = try await boards.list(accountId: "999", requestOptions: tagged)
        _ = try await boards.list(accountId: "999", options: ListBoardOptions(maxItems: 3), requestOptions: tagged)
        #expect(await fake.listed == [nil, 2, nil, 3])
        // A convenience passes on the options it was given, and fills in empty ones only for what it omits.
        #expect(await fake.tags == [nil, nil, "t", "t"])
    }

    /// A page sibling is a requirement too: a fake answers a page read, and a
    /// caller walks it by hand through the conveniences on the protocol type.
    @Test func aFakeAnswersAPageReadThroughTheConveniences() async throws {
        let fake = RecordingBoards()
        let boards: any BoardsServiceProtocol = fake
        let first = try await boards.listPage(accountId: "999")
        _ = try await boards.listPage(accountId: "999", continuation: first.next)
        #expect(await fake.paged == [nil, "https://fizzy.do/999/boards?page=2"])
    }

    @Test func aPageSiblingsOptionalWalkQueryHasConveniencesToo() async throws {
        let fake = RecordingSearch()
        let cards: any CardsServiceProtocol = fake
        _ = try await cards.searchPage(accountId: "999", q: "bug")
        _ = try await cards.searchPage(accountId: "999", continuation: "https://fizzy.do/999/cards/search?page=2")
        #expect(await fake.searched == ["bug", nil])
    }

    @Test func anUnfakedPageReadThrowsNotFaked() async throws {
        let fake: any BoardsServiceProtocol = FakeBoards(board: try board())
        do {
            _ = try await fake.listPage(accountId: "999", continuation: nil)
            Issue.record("an unfaked page read must throw")
        } catch let error as NotFakedError {
            #expect(error == NotFakedError(
                service: "BoardsService", method: "listPage", requirement: "listPage(accountId:continuation:requestOptions:)"))
        }
    }

    /// A fake written against the convenience's shape compiles (it only
    /// shadows the convenience), so the error a caller of the protocol type
    /// gets names the requirement and the parameter the fake is missing.
    @Test func aFakeMissingRequestOptionsIsToldWhichRequirementToImplement() async throws {
        struct StaleFake: BoardsServiceProtocol, FizzyFake {
            let board: Board
            func get(accountId: String, boardId: String) async throws -> Board { board }
        }
        let boards: any BoardsServiceProtocol = StaleFake(board: try board())
        do {
            _ = try await boards.get(accountId: "999", boardId: "1")
            Issue.record("expected NotFakedError")
        } catch let error as NotFakedError {
            #expect(error.requirement == "get(accountId:boardId:requestOptions:)")
            #expect(error.description ==
                "BoardsServiceProtocol.get(accountId:boardId:requestOptions:) isn't faked. "
                    + "If you implemented get(accountId:boardId:), add requestOptions _: RequestOptions")
        }
    }

    @Test func aNotFakedErrorWithoutARequirementNamesTheMarker() {
        #expect(NotFakedError(service: "BoardsService", method: "get").description
            == "BoardsService.get is not faked: implement it in the fake that conforms to FizzyFake")
    }

    /// The other direction from the conformance: every public method on a
    /// generated service class is a protocol requirement with the same
    /// signature, defaults aside, so a caller holding the protocol type
    /// reaches all of it and a `FizzyFake` can answer all of it. A sibling
    /// the class gains that the protocol emitter does not learn about fails
    /// here by name; whole signatures, not names, so one overload of a pair
    /// cannot cover the other. The compiler holds the opposite direction: the
    /// class must witness every requirement, since it does not conform to
    /// `FizzyFake`.
    @Test func everyPublicServiceMethodIsAProtocolRequirement() throws {
        let files = try generatedServiceFiles()
        #expect(files.count >= 16)
        var checked = 0
        var pages = 0
        for file in files {
            let name = String(file.dropLast(".swift".count))
            let source = try String(contentsOf: servicesDir.appendingPathComponent(file), encoding: .utf8)
            let protoParts = source.components(separatedBy: "public protocol \(name)Protocol: Sendable {\n")
            let classParts = source.components(separatedBy: "public final class \(name): BaseService, @unchecked Sendable {\n")
            guard protoParts.count == 2, classParts.count == 2 else {
                Issue.record("\(file): no single protocol and class to compare")
                continue
            }
            let requirements = Set(protoParts[1].components(separatedBy: "\n}\n")[0]
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
            for line in classParts[1].components(separatedBy: "\n}\n")[0].split(separator: "\n")
            where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                && line.range(of: #"\bfunc\b"#, options: .regularExpression) != nil {
                // Every line declaring a function is held to the generator's one
                // shape, whatever attributes or modifiers it carries or in what
                // order: anything else fails here rather than being skipped.
                guard line.hasPrefix("    public func "), line.hasSuffix(" {") else {
                    Issue.record("\(file): a method declaration outside the generated one-line shape: \(line)")
                    continue
                }
                let signature = String(line.dropFirst("    public ".count).dropLast(" {".count))
                    .replacingOccurrences(of: " = nil", with: "")
                    .replacingOccurrences(of: " = .init()", with: "")
                #expect(!signature.contains(" = "), "\(file): a default this test cannot strip: \(line)")
                #expect(requirements.contains(signature), "\(file): \(signature) is not a requirement of \(name)Protocol")
                checked += 1
                if signature.contains("Page(") { pages += 1 }
            }
        }
        // 112 operations and their 13 page siblings.
        #expect(checked >= 125, "checked only \(checked) methods")
        #expect(pages >= 13, "checked only \(pages) page siblings")
    }

    /// The conformance is what the protocol is for, and it is emitted per
    /// service file; a generator that stopped emitting it for one service
    /// would compile clean, so hold the roster here.
    @Test func everyGeneratedServiceConformsToItsProtocol() throws {
        let files = try generatedServiceFiles()
        #expect(files.count >= 16)
        for file in files {
            let name = String(file.dropLast(".swift".count))
            let source = try String(contentsOf: servicesDir.appendingPathComponent(file), encoding: .utf8)
            #expect(source.contains("public protocol \(name)Protocol: Sendable {"), "\(file)")
            #expect(source.contains("extension \(name)Protocol where Self: FizzyFake {"), "\(file)")
            #expect(source.contains("extension \(name): \(name)Protocol {}"), "\(file)")
        }
    }
}
