import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A next link or a saved continuation naming a user or password is refused
/// as `usage` before an executor, the transport or a request hook sees it,
/// under an app's executor and the default stack alike, and the refusal names
/// the origin only. Same-origin and same-path checks alone let such a URL
/// through, and an app executor's HTTP stack may turn its userinfo into
/// credentials of its own.
@Suite("Userinfo in pagination URLs")
struct PaginationUserinfoTests {
    typealias AppExecutor = ExecutorTests.AppExecutor
    typealias Recorder = RequestOptionsTests.Recorder

    static let user = "alice-synthetic"
    static let password = "hunter2-synthetic"
    static let credentialed = "https://\(user):\(password)@app.fizzy.do/999/boards.json?page=2"
    static let nextLink = "<\(credentialed)>; rel=\"next\""

    /// Every request URL a hook saw, and every operation's error.
    final class Seen: FizzyHooks, @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [String] = []
        private var _errors: [String] = []
        var urls: [String] { lock.withLock { _urls } }
        var errors: [String] { lock.withLock { _errors } }
        func onRequestStart(_ info: RequestInfo) { lock.withLock { _urls.append(info.url) } }
        func onRequestEnd(_ info: RequestInfo, result: RequestResult) {}
        func onOperationEnd(_ info: OperationInfo, result: OperationResult) {
            if let error = result.error { lock.withLock { _errors.append(String(describing: error)) } }
        }
    }

    enum Path: String, CaseIterable, Sendable { case appExecutor, defaultStack }
    enum Shape: String, CaseIterable, Sendable { case walk, pageRead, continuation }

    /// The client under test and a count of what reached its sender.
    static func boards(_ path: Path, hooks: Seen) throws -> (BoardsService, @Sendable () -> [String]) {
        let page1 = RequestOptionsTests.boardList
        switch path {
        case .appExecutor:
            let app = AppExecutor { n, _ in ExecutorTests.ok(page1, headers: n == 1 ? ["Link": nextLink] : [:]) }
            let client = try FizzyClient(executor: app, userAgent: "test-suite", hooks: hooks)
            return (client.boards, { app.requests.map(\.url.absoluteString) })
        case .defaultStack:
            let t = Recorder { n, _ in RequestOptionsTests.ok(page1, headers: n == 1 ? ["Link": nextLink] : [:]) }
            let client = FizzyClient(
                tokenProvider: StaticTokenProvider("secret"), userAgent: "test-suite",
                config: FizzyConfig(enableRetry: false), hooks: hooks, transport: t)
            return (client.boards, { t.sent.compactMap { $0.request.url?.absoluteString } })
        }
    }

    static func run(_ shape: Shape, _ boards: BoardsService) async throws {
        switch shape {
        case .walk: _ = try await boards.list(accountId: "999")
        case .pageRead: _ = try await boards.listPage(accountId: "999")
        case .continuation: _ = try await boards.listPage(accountId: "999", continuation: credentialed)
        }
    }

    @Test("A credentialed next link or continuation is refused before anything sees it",
          arguments: Path.allCases, Shape.allCases)
    func aCredentialedPaginationURLIsRefused(path: Path, shape: Shape) async throws {
        let hooks = Seen()
        let (boards, sent) = try Self.boards(path, hooks: hooks)
        var message = ""
        do {
            try await Self.run(shape, boards)
            Issue.record("\(path) \(shape): expected a usage error")
        } catch FizzyError.usage(let m, let hint) {
            message = m + " " + (hint ?? "")
        } catch {
            Issue.record("\(path) \(shape): expected usage, got \(error)")
        }
        #expect(message.contains("https://app.fizzy.do"), "the refusal names the origin: \(message)")
        let exposed = sent() + hooks.urls + hooks.errors + [message]
        let leaks = exposed.filter { $0.contains(Self.user) || $0.contains(Self.password) }
        #expect(leaks.isEmpty, "\(path) \(shape): the userinfo reached \(leaks)")
        // Only the first page went out; a continuation sends nothing.
        #expect(sent() == (shape == .continuation ? [] : ["https://app.fizzy.do/999/boards.json"]))
        #expect(hooks.urls == sent())
    }
}
