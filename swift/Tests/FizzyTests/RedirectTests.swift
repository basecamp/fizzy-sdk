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

/// A redirect off the Fizzy origin is refused before anything is sent there, so no
/// credential the auth strategy set — Authorization, Cookie, or a header of the
/// caller's own — can follow it. Two real listeners on 127.0.0.1 and the shipped
/// `URLSessionTransport`, so the redirect is the one URLSession would follow —
/// on Darwin and on swift-corelibs-foundation alike.
@Suite("Redirects")
struct RedirectTests {
    /// An HTTP/1.1 listener on 127.0.0.1 over plain POSIX sockets, so it runs where
    /// Network.framework doesn't. Records each request head it is sent and answers
    /// it with `respond`, one request per connection.
    final class Listener: @unchecked Sendable {
        private let fd: Int32
        private let lock = NSLock()
        private var heads: [String] = []
        private var payloads: [String] = []
        private var stopped = false
        private let finished = DispatchSemaphore(value: 0)
        private let respond: @Sendable (String) -> String
        let origin: String

        var requests: [String] { lock.withLock { heads } }
        /// Each request's body, read to its Content-Length, in the order of `requests`.
        var bodies: [String] { lock.withLock { payloads } }
        private var isStopped: Bool { lock.withLock { stopped } }

        init(respond: @escaping @Sendable (String) -> String) throws {
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            guard fd >= 0 else { throw POSIXError(.EIO) }
            var address = sockaddr_in()
            #if canImport(Darwin)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            guard bound == 0, named == 0, listen(fd, 16) == 0 else {
                close(fd)
                throw POSIXError(.EADDRNOTAVAIL)
            }
            self.fd = fd
            self.respond = respond
            self.origin = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
            let thread = Thread { [self] in acceptLoop() }
            thread.start()
        }

        /// Stops accepting and waits for the accept loop to close the socket.
        func stop() {
            lock.withLock { stopped = true }
            finished.wait()
        }

        private func acceptLoop() {
            while !isStopped {
                var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if poll(&ready, 1, 50) > 0 {
                    let connection = accept(fd, nil, nil)
                    if connection >= 0 { serve(connection) }
                }
            }
            close(fd)
            finished.signal()
        }

        private func serve(_ connection: Int32) {
            #if canImport(Darwin)
            var on: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let sendFlags: Int32 = 0
            #else
            let sendFlags = Int32(MSG_NOSIGNAL)
            #endif
            var received = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            let separator = Data("\r\n\r\n".utf8)
            var headEnd: Range<Data.Index>?
            while headEnd == nil {
                let count = recv(connection, &buffer, buffer.count, 0)
                if count <= 0 { break }
                received.append(contentsOf: buffer[0..<count])
                headEnd = received.range(of: separator)
            }
            if let headEnd, let head = String(data: received[..<headEnd.upperBound], encoding: .utf8) {
                // The body is read to its Content-Length before the reply, so a
                // request with one is answered, not reset.
                let length = RedirectTests.header("Content-Length", in: head).flatMap { Int($0) } ?? 0
                var body = Data(received[headEnd.upperBound...])
                while body.count < length {
                    let count = recv(connection, &buffer, buffer.count, 0)
                    if count <= 0 { break }
                    body.append(contentsOf: buffer[0..<count])
                }
                lock.withLock {
                    heads.append(head)
                    payloads.append(String(decoding: body, as: UTF8.self))
                }
                let reply = Array(respond(head).utf8)
                var sent = 0
                while sent < reply.count {
                    let count = reply[sent...].withUnsafeBytes { send(connection, $0.baseAddress, $0.count, sendFlags) }
                    if count <= 0 { break }
                    sent += count
                }
            }
            close(connection)
        }
    }

    /// Hands back one scripted response, unfollowed, the way a custom `Transport`
    /// may: HTTPClient's own refusal is all that stands between it and the caller.
    struct ScriptedRedirect: Transport {
        let location: String

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": location]
            )!
            return (Data(), response)
        }
    }

    struct HeaderAuth: AuthStrategy {
        func authenticate(_ request: inout URLRequest) async throws {
            request.setValue("custom-secret", forHTTPHeaderField: "X-Api-Key")
        }
    }

    static let board = #"{"id":"abc123","name":"Board","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/boards/abc123"}"#

    static func ok(_ body: String, link: String? = nil) -> String {
        let linkLine = link.map { "Link: \($0)\r\n" } ?? ""
        return "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\(linkLine)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }

    static func found(_ location: String) -> String {
        "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }

    static let strategies: [(String, any AuthStrategy)] = [
        ("bearer", BearerAuth(tokenProvider: StaticTokenProvider("bearer-secret"))),
        ("cookie", CookieAuth(sessionToken: "session-secret")),
        ("custom", HeaderAuth()),
    ]

    /// The Host a request head names, so a reply can point back at its own origin.
    static func hostHeader(_ head: String) -> String {
        let line = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("host:") } ?? "host:"
        return line.dropFirst(5).trimmingCharacters(in: .whitespaces)
    }

    /// The usage error a call threw, or a recorded issue naming what it got instead.
    static func usageMessage(_ call: () async throws -> Void) async -> String? {
        do {
            try await call()
            Issue.record("expected a usage error, got success")
        } catch FizzyError.usage(let message, _) {
            return message
        } catch {
            Issue.record("expected a usage error, got \(error)")
        }
        return nil
    }

    @Test("A redirect off the origin is refused with nothing sent there", arguments: 0..<3)
    func refusesARedirectOffTheOrigin(strategy index: Int) async throws {
        let (name, auth) = Self.strategies[index]
        let foreign = try Listener { _ in Self.ok(Self.board) }
        defer { foreign.stop() }
        let foreignOrigin = foreign.origin
        let api = try Listener { _ in Self.found("\(foreignOrigin)/collect?sig=1") }
        defer { api.stop() }

        let client = FizzyClient(auth: auth, userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: api.origin))
        let message = await Self.usageMessage { _ = try await client.boards.get(accountId: "999", boardId: "abc123") }

        #expect(foreign.requests.isEmpty, "\(name): the foreign origin received \(foreign.requests)")
        #expect(api.requests.count == 1, "\(name): a refused redirect is not retried")
        #expect(message?.contains(foreignOrigin) == true, "\(name): \(String(describing: message))")
        #expect(message?.contains("/collect") == false, "\(name): \(String(describing: message))")
    }

    @Test("A redirect on the same origin is followed with credentials")
    func followsARedirectOnTheSameOrigin() async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ") ? Self.found("/999/boards/moved") : Self.ok(Self.board)
        }
        defer { api.stop() }

        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        let board = try await client.boards.get(accountId: "999", boardId: "abc123")

        #expect(board.id == "abc123")
        let requests = api.requests
        #expect(requests.count == 2)
        #expect(requests.last?.hasPrefix("GET /999/boards/moved ") == true)
        #expect(requests.last?.lowercased().contains("cookie: session_token=session-secret") == true)
    }

    /// What a `configure` hook saw, one URL per request it configured.
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [String] = []
        func record(_ url: URL?) { lock.withLock { urls.append(url?.path ?? "") } }
        var paths: [String] { lock.withLock { urls } }
    }

    /// The value of one header in a recorded request head, or nil.
    static func header(_ name: String, in head: String) -> String? {
        let prefix = name.lowercased() + ":"
        let line = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix(prefix) }
        return line.map { $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) }
    }

    /// The shipped transport follows a same-origin redirect as the SDK sends the
    /// first request: from the SDK's request, with the caller's headers, then
    /// `configure` over the hop's own URL. A `configure` that signs the method
    /// and path signs the second path on the second request, not the first's.
    @Test("A same-origin redirect hop gets the caller's headers and configure again")
    func reappliesRequestOptionsOnASameOriginHop() async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ") ? Self.found("/999/boards/moved") : Self.ok(Self.board)
        }
        defer { api.stop() }

        let seen = Seen()
        let options = RequestOptions(headers: ["X-Trace": "caller-trace"]) { request in
            seen.record(request.url)
            let stamp = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
            // addValue, so a stamp left from the first hop would show as a list.
            request.addValue(stamp, forHTTPHeaderField: "X-Stamp")
            // Set on the first path only: the hop must not inherit it.
            if request.url?.path.hasSuffix("/abc123") == true {
                request.setValue("first-only", forHTTPHeaderField: "X-First")
            }
            // configure may replace a caller header; the hop starts from the caller's again.
            request.setValue("configured \(request.url?.path ?? "")", forHTTPHeaderField: "X-Trace")
        }
        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        let board = try await client.boards.get(accountId: "999", boardId: "abc123", requestOptions: options)

        #expect(board.id == "abc123")
        let requests = api.requests
        try #require(requests.count == 2, "\(requests)")
        #expect(seen.paths == ["/999/boards/abc123", "/999/boards/moved"])
        #expect(Self.header("X-Stamp", in: requests[0]) == "GET /999/boards/abc123")
        #expect(Self.header("X-Stamp", in: requests[1]) == "GET /999/boards/moved")
        #expect(Self.header("X-First", in: requests[0]) == "first-only")
        #expect(Self.header("X-First", in: requests[1]) == nil)
        #expect(Self.header("X-Trace", in: requests[1]) == "configured /999/boards/moved")
        #expect(Self.header("Cookie", in: requests[1]) == "session_token=session-secret")
    }

    /// Without `configure`, the caller's headers ride the hop as they rode the first request.
    @Test("A same-origin redirect hop carries the caller's headers")
    func carriesCallerHeadersOnASameOriginHop() async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ") ? Self.found("/999/boards/moved") : Self.ok(Self.board)
        }
        defer { api.stop() }

        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        _ = try await client.boards.get(
            accountId: "999", boardId: "abc123", requestOptions: RequestOptions(headers: ["X-Trace": "caller-trace"]))

        let requests = api.requests
        try #require(requests.count == 2, "\(requests)")
        #expect(Self.header("X-Trace", in: requests[1]) == "caller-trace")
    }

    /// configure's method guard holds on a hop: the hop is not sent, and the
    /// usage error, not the redirect, is the answer.
    @Test("A configure that changes a hop's method is refused with the hop unsent")
    func refusesAConfigureChangingAHopsMethod() async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ") ? Self.found("/999/boards/moved") : Self.ok(Self.board)
        }
        defer { api.stop() }

        let options = RequestOptions { request in
            if request.url?.path.hasSuffix("/moved") == true { request.httpMethod = "DELETE" }
        }
        let hooks = RequestOptionsTests.StartEnd()
        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin),
            hooks: hooks
        )
        let message = await Self.usageMessage {
            _ = try await client.boards.get(accountId: "999", boardId: "abc123", requestOptions: options)
        }

        #expect(api.requests.count == 1, "followed: \(api.requests)")
        #expect(message == "RequestOptions.configure may not change the request's method")
        // The attempt that started ends, though no response was read.
        #expect(hooks.counts == (1, 1))
    }

    /// Each hop of a chain starts from the SDK's request, not from the hop before:
    /// a header `configure` set on the second request only is not on the third.
    @Test("Every hop of a same-origin redirect chain is rebuilt from the SDK's request")
    func rebuildsEveryHopOfAChain() async throws {
        let api = try Listener { head in
            if head.hasPrefix("GET /999/boards/abc123 ") { return Self.found("/999/boards/moved") }
            if head.hasPrefix("GET /999/boards/moved ") { return Self.found("/999/boards/final") }
            return Self.ok(Self.board)
        }
        defer { api.stop() }

        let seen = Seen()
        let options = RequestOptions { request in
            seen.record(request.url)
            request.addValue("\(request.httpMethod ?? "GET") \(request.url?.path ?? "")", forHTTPHeaderField: "X-Stamp")
            if request.url?.path.hasSuffix("/moved") == true {
                request.setValue("second-only", forHTTPHeaderField: "X-Second")
            }
        }
        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        _ = try await client.boards.get(accountId: "999", boardId: "abc123", requestOptions: options)

        let requests = api.requests
        try #require(requests.count == 3, "\(requests)")
        #expect(seen.paths == ["/999/boards/abc123", "/999/boards/moved", "/999/boards/final"])
        #expect(requests.map { Self.header("X-Stamp", in: $0) } == [
            "GET /999/boards/abc123", "GET /999/boards/moved", "GET /999/boards/final",
        ])
        #expect(Self.header("X-Second", in: requests[1]) == "second-only")
        #expect(Self.header("X-Second", in: requests[2]) == nil)
    }

    /// A walk's follow-up page is sent through the same transport entry point: a
    /// redirect on it is followed with `configure` over the hop's own URL.
    @Test("A redirect on a walk's next page gets configure again")
    func reappliesRequestOptionsOnANextPageHop() async throws {
        let api = try Listener { head in
            if head.hasPrefix("GET /999/boards.json?page=2 ") { return Self.found("/999/boards.json?page=3") }
            if head.hasPrefix("GET /999/boards.json?page=3 ") { return Self.ok("[\(Self.board)]") }
            return Self.ok("[\(Self.board)]", link: "</999/boards.json?page=2>; rel=\"next\"")
        }
        defer { api.stop() }

        let seen = Seen()
        let options = RequestOptions { request in
            seen.record(request.url)
            let target = [request.url?.path, request.url?.query].compactMap { $0 }.joined(separator: "?")
            request.addValue(target, forHTTPHeaderField: "X-Stamp")
        }
        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        let boards = try await client.boards.list(accountId: "999", requestOptions: options)

        #expect(boards.count == 2)
        let requests = api.requests
        try #require(requests.count == 3, "\(requests)")
        #expect(requests.map { Self.header("X-Stamp", in: $0) } == [
            "/999/boards.json", "/999/boards.json?page=2", "/999/boards.json?page=3",
        ])
        #expect(seen.paths.count == 3)
    }

    /// An app's executor wrapping a `DefaultExecutor`: it rewrites one header and
    /// hands the request on, as a logging or routing wrapper would.
    struct Wrapper: RequestExecutor {
        let inner: DefaultExecutor
        let header: (name: String, value: String)?

        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            let request = header.map { request.settingHeader($0.name, $0.value) } ?? request
            return try await inner.execute(request)
        }
    }

    static func executorRequest(_ origin: String, options: RequestOptions, headers: [String: String] = [:]) -> ExecutorRequest {
        ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", url: URL(string: "\(origin)/999/boards/abc123")!,
            headers: ["User-Agent": "redirect-tests/1.0", "Accept": "application/json"].merging(headers) { $1 },
            idempotent: true, requestOptions: options)
    }

    /// The default executor sends through the same stack, so a same-origin hop
    /// its `URLSessionTransport` follows gets `configure` again over the hop's
    /// own URL, from the SDK's request: the stamp is the hop's alone, not the
    /// first request's carried over or added to.
    @Test("A redirect hop under a wrapped DefaultExecutor gets configure again")
    func reappliesConfigureOnAHopUnderAWrappedDefaultExecutor() async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ") ? Self.found("/999/boards/moved") : Self.ok(Self.board)
        }
        defer { api.stop() }

        let seen = Seen()
        let options = RequestOptions { request in
            seen.record(request.url)
            // addValue, so a stamp left from the first request would show as a list.
            request.addValue("\(request.httpMethod ?? "GET") \(request.url?.path ?? "")", forHTTPHeaderField: "X-Stamp")
        }
        let inner = DefaultExecutor(
            accessToken: "bearer-secret", userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: api.origin))
        let response = try await Wrapper(inner: inner, header: nil).execute(Self.executorRequest(api.origin, options: options))

        #expect(response.status == 200)
        let requests = api.requests
        try #require(requests.count == 2, "\(requests)")
        #expect(seen.paths == ["/999/boards/abc123", "/999/boards/moved"])
        #expect(requests.map { Self.header("X-Stamp", in: $0) } == ["GET /999/boards/abc123", "GET /999/boards/moved"])
    }

    /// A hop re-applies the header set the attempt applied, the executor
    /// request's as the wrapper left it, not the request options' own: a value
    /// the wrapper changed holds on the hop as it held on the first request.
    @Test("A redirect hop under a wrapped DefaultExecutor keeps the wrapper's header")
    func keepsTheWrappersHeaderOnAHop() async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ") ? Self.found("/999/boards/moved") : Self.ok(Self.board)
        }
        defer { api.stop() }

        let options = RequestOptions(headers: ["X-Trace": "caller-trace"]) { request in
            request.setValue("configured", forHTTPHeaderField: "X-Configured")
        }
        let inner = DefaultExecutor(
            accessToken: "bearer-secret", userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: api.origin))
        _ = try await Wrapper(inner: inner, header: ("X-Trace", "wrapper-trace"))
            .execute(Self.executorRequest(api.origin, options: options, headers: ["X-Trace": "caller-trace"]))

        let requests = api.requests
        try #require(requests.count == 2, "\(requests)")
        #expect(requests.map { Self.header("X-Trace", in: $0) } == ["wrapper-trace", "wrapper-trace"])
        #expect(requests.map { Self.header("X-Configured", in: $0) } == ["configured", "configured"])
    }

    /// What a `configure` hook was handed, before it changed anything.
    struct Handed: Equatable {
        let method: String?
        let body: String?
        let hasBodyStream: Bool
        let timeout: TimeInterval
        let cachePolicy: URLRequest.CachePolicy
        let headers: [String: String]

        init(_ request: URLRequest) {
            method = request.httpMethod
            body = request.httpBody.map { String(decoding: $0, as: UTF8.self) }
            hasBodyStream = request.httpBodyStream != nil
            timeout = request.timeoutInterval
            cachePolicy = request.cachePolicy
            headers = request.allHTTPHeaderFields ?? [:]
        }
    }

    final class HandedLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Handed] = []
        func record(_ request: URLRequest) { lock.withLock { entries.append(Handed(request)) } }
        var all: [Handed] { lock.withLock { entries } }
    }

    /// A `configure` that rewrites the body and other request properties, as a
    /// signing hook may: it appends to `httpBody`, so a hop that started from
    /// the request as sent would carry the suffix twice.
    static func bodyRewriting(_ log: HandedLog) -> RequestOptions {
        RequestOptions { request in
            log.record(request)
            // Signed over the hop's own path, so the body on the wire names the hop it was built for.
            if let body = request.httpBody { request.httpBody = body + Data("#signed \(request.url?.path ?? "")".utf8) }
            request.timeoutInterval += 7
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }
    }

    static func redirect(_ status: Int, _ location: String) -> String {
        "HTTP/1.1 \(status) Redirect\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }

    static func redirect(_ status: Int, _ location: String, requestId: String) -> String {
        "HTTP/1.1 \(status) Redirect\r\nLocation: \(location)\r\nX-Request-Id: \(requestId)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }

    static let redirectStatuses = [301, 302, 303, 307, 308]

    /// The three writes a board takes, each answered by a same-origin redirect.
    enum Write: String, CaseIterable, Sendable {
        case post = "POST", patch = "PATCH", delete = "DELETE"

        var requestLine: String {
            switch self {
            case .post: "POST /999/boards.json "
            case .patch: "PATCH /999/boards/abc123 "
            case .delete: "DELETE /999/boards/abc123 "
            }
        }

        func send(_ client: FizzyClient, _ options: RequestOptions) async throws {
            switch self {
            case .post:
                _ = try await client.boards.create(
                    accountId: "999", req: CreateBoardRequest(name: "Board"), requestOptions: options)
            case .patch:
                _ = try await client.boards.update(
                    accountId: "999", boardId: "abc123", req: UpdateBoardRequest(name: "Board"), requestOptions: options)
            case .delete:
                try await client.boards.delete(accountId: "999", boardId: "abc123", requestOptions: options)
            }
        }
    }

    /// A write's redirect is never followed, on the origin either (basecamp-sdk
    /// SPEC §13 "Redirect Handling"): a 307 or 308 would resend the body to a
    /// resource the caller never named, and a 301, 302 or 303 would turn the
    /// write into a GET whose 200 reads as its answer though nothing was
    /// written. The 3xx is the answer, `api_error` with its status and request
    /// id, after exactly one request: not retried, nothing sent to the
    /// Location, and `configure` handed only the first request.
    @Test("A write's same-origin redirect is not followed",
          arguments: Write.allCases, [301, 302, 303, 307, 308])
    func doesNotFollowAWritesRedirect(write: Write, status: Int) async throws {
        let api = try Listener { head in
            head.hasPrefix(write.requestLine)
                ? Self.redirect(status, "/999/boards/moved.json", requestId: "req-\(status)")
                : Self.ok(Self.board)
        }
        defer { api.stop() }

        let log = HandedLog()
        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        do {
            try await write.send(client, Self.bodyRewriting(log))
            Issue.record("\(write.rawValue) answered \(status) succeeded")
        } catch let error as FizzyError {
            guard case .api = error else {
                Issue.record("\(write.rawValue) answered \(status) surfaced \(error), not api_error")
                return
            }
            #expect(error.httpStatusCode == status)
            #expect(error.requestId == "req-\(status)")
        }

        let requests = api.requests
        #expect(requests.count == 1, "followed or retried: \(requests)")
        #expect(requests.first?.hasPrefix(write.requestLine) == true)
        #expect(log.all.count == 1, "configure was handed a hop: \(log.all)")
    }

    /// The same with no request options, the transport's plain path.
    @Test("A write's same-origin redirect is not followed without request options", arguments: [302, 307])
    func doesNotFollowAWritesRedirectWithoutOptions(status: Int) async throws {
        let api = try Listener { head in
            head.hasPrefix("PATCH ")
                ? Self.redirect(status, "/999/boards/moved.json", requestId: "req-\(status)")
                : Self.ok(Self.board)
        }
        defer { api.stop() }

        let client = FizzyClient(
            accessToken: "bearer-secret", userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: api.origin))
        do {
            _ = try await client.boards.update(accountId: "999", boardId: "abc123", req: UpdateBoardRequest(name: "Board"))
            Issue.record("PATCH answered \(status) succeeded")
        } catch let error as FizzyError {
            #expect(error.httpStatusCode == status, "\(error)")
            #expect(error.requestId == "req-\(status)")
        }
        #expect(api.requests.count == 1, "followed or retried: \(api.requests)")
    }

    /// The fizzy refusals come first for a write too: a write redirected off
    /// the origin is still the usage refusal, not `api_error`.
    @Test("A write's redirect off the origin is still the usage refusal")
    func refusesAWritesRedirectOffTheOrigin() async throws {
        let other = try Listener { _ in Self.ok(Self.board) }
        defer { other.stop() }
        let api = try Listener { _ in Self.redirect(307, "\(other.origin)/999/boards/moved.json", requestId: "req-307") }
        defer { api.stop() }

        let client = FizzyClient(
            accessToken: "bearer-secret", userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: api.origin))
        let message = await Self.usageMessage {
            _ = try await client.boards.create(accountId: "999", req: CreateBoardRequest(name: "Board"))
        }
        #expect(message == "Redirect off the Fizzy origin to \(other.origin) refused")
        #expect(api.requests.count == 1)
        #expect(other.requests.isEmpty, "sent off the origin: \(other.requests)")
    }

    /// A read's same-origin redirect is still followed, whatever its status.
    @Test("A read's same-origin redirect is followed", arguments: [301, 302, 303, 307, 308])
    func followsAReadsRedirect(status: Int) async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ")
                ? Self.redirect(status, "/999/boards/moved", requestId: "req-\(status)")
                : Self.ok(Self.board)
        }
        defer { api.stop() }

        let client = FizzyClient(
            accessToken: "bearer-secret", userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: api.origin))
        let board = try await client.boards.get(accountId: "999", boardId: "abc123")
        #expect(board.name == "Board")
        let requests = api.requests
        try #require(requests.count == 2, "\(requests)")
        #expect(requests[1].hasPrefix("GET /999/boards/moved "))
    }

    /// The default executor hands a write's redirect back as the response it
    /// is (basecamp-sdk SPEC §13 "Request Executor" rule 4), one request, and a
    /// client on it maps it to `api_error`.
    @Test("The default executor returns a write's same-origin redirect", arguments: [302, 307])
    func defaultExecutorReturnsAWritesRedirect(status: Int) async throws {
        let api = try Listener { head in
            head.hasPrefix("PATCH ")
                ? Self.redirect(status, "/999/boards/moved.json", requestId: "req-\(status)")
                : Self.ok(Self.board)
        }
        defer { api.stop() }

        let executor = DefaultExecutor(
            accessToken: "bearer-secret", userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: api.origin))
        let response = try await executor.execute(ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "UpdateBoard", resourceType: "board", isMutation: true),
            method: "PATCH", url: URL(string: "\(api.origin)/999/boards/abc123")!,
            headers: ["User-Agent": "redirect-tests/1.0", "Accept": "application/json", "Content-Type": "application/json"],
            body: .data(Data(#"{"name":"Board"}"#.utf8), contentType: "application/json"), idempotent: true))
        #expect(response.status == status)
        #expect(api.requests.count == 1, "followed: \(api.requests)")

        let client = try FizzyClient(executor: executor, userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: api.origin))
        do {
            _ = try await client.boards.update(accountId: "999", boardId: "abc123", req: UpdateBoardRequest(name: "Board"))
            Issue.record("PATCH answered \(status) succeeded")
        } catch let error as FizzyError {
            #expect(error.httpStatusCode == status, "\(error)")
            #expect(error.requestId == "req-\(status)")
        }
        #expect(api.requests.count == 2, "the client's update was followed or retried: \(api.requests)")
    }

    /// URLSession drops `Authorization` from the request it builds for a
    /// redirect, even on the same origin. The hop is rebuilt from the SDK's
    /// request, so a bearer client's credential rides a followed same-origin
    /// hop as a cookie client's does, with request options or without.
    @Test("A same-origin hop carries the bearer token", arguments: [false, true])
    func carriesTheBearerTokenOnASameOriginHop(withOptions: Bool) async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ") ? Self.found("/999/boards/moved") : Self.ok(Self.board)
        }
        defer { api.stop() }

        let client = FizzyClient(
            auth: BearerAuth(tokenProvider: StaticTokenProvider("bearer-secret")),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        let options = withOptions ? RequestOptions(headers: ["X-Trace": "caller-trace"]) : RequestOptions()
        _ = try await client.boards.get(accountId: "999", boardId: "abc123", requestOptions: options)

        let requests = api.requests
        try #require(requests.count == 2, "\(requests)")
        #expect(requests.map { Self.header("Authorization", in: $0) } == ["Bearer bearer-secret", "Bearer bearer-secret"])
    }

    /// A `configure` hook that puts `user:pass@` into the URL on paths ending `suffix`.
    static func userinfoAdding(onPathEnding suffix: String) -> RequestOptions {
        RequestOptions { request in
            guard let url = request.url, url.path.hasSuffix(suffix),
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
            components.user = "user"
            components.password = "hunter2"
            request.url = components.url
        }
    }

    /// Same origin, but a user or password in the URL is a credential: refused
    /// before the first request is sent, named by origin only.
    @Test("A configure that puts userinfo in the URL is refused with nothing sent")
    func refusesAConfigureAddingUserinfo() async throws {
        let api = try Listener { _ in Self.ok(Self.board) }
        defer { api.stop() }

        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        let message = await Self.usageMessage {
            _ = try await client.boards.get(
                accountId: "999", boardId: "abc123", requestOptions: Self.userinfoAdding(onPathEnding: "/abc123"))
        }

        #expect(api.requests.isEmpty, "sent: \(api.requests)")
        #expect(message == "RequestOptions.configure put credentials in the request's URL for \(api.origin)")
        #expect(message?.contains("user") == false)
        #expect(message?.contains("hunter2") == false)
    }

    /// The same guard on a redirect hop: the hop is not sent.
    @Test("A configure that puts userinfo in a hop's URL is refused with the hop unsent")
    func refusesAConfigureAddingUserinfoOnAHop() async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ") ? Self.found("/999/boards/moved") : Self.ok(Self.board)
        }
        defer { api.stop() }

        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        let message = await Self.usageMessage {
            _ = try await client.boards.get(
                accountId: "999", boardId: "abc123", requestOptions: Self.userinfoAdding(onPathEnding: "/moved"))
        }

        #expect(api.requests.count == 1, "followed: \(api.requests)")
        #expect(message == "RequestOptions.configure put credentials in the request's URL for \(api.origin)")
        #expect(message?.contains("hunter2") == false)
    }

    @Test("A same-origin redirect carrying userinfo is refused, the userinfo unnamed")
    func refusesASameOriginRedirectCarryingCredentials() async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ")
                ? Self.found("http://user:hunter2@\(Self.hostHeader(head))/999/boards/moved")
                : Self.ok(Self.board)
        }
        defer { api.stop() }

        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )
        let message = await Self.usageMessage { _ = try await client.boards.get(accountId: "999", boardId: "abc123") }

        #expect(api.requests.count == 1, "followed: \(api.requests)")
        #expect(message?.contains("credentials") == true, "\(String(describing: message))")
        #expect(message?.contains("off the") == false, "\(String(describing: message))")
        #expect(message?.contains("user") == false, "\(String(describing: message))")
        #expect(message?.contains("hunter2") == false, "\(String(describing: message))")
    }

    @Test("A handed-back redirect carrying userinfo is refused, the userinfo unnamed")
    func refusesAHandedBackRedirectCarryingCredentials() async throws {
        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: "https://fizzy.do"),
            transport: ScriptedRedirect(location: "https://user:hunter2@fizzy.do/999/boards/moved")
        )
        let message = await Self.usageMessage { _ = try await client.boards.get(accountId: "999", boardId: "abc123") }

        #expect(message == "Redirect to a URL carrying credentials refused")
    }

    @Test("A handed-back redirect differing only in case is not refused as off-origin")
    func treatsOriginCaseInsensitively() async throws {
        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: "https://fizzy.do"),
            transport: ScriptedRedirect(location: "HTTPS://FIZZY.DO/999/boards/moved")
        )
        do {
            _ = try await client.boards.get(accountId: "999", boardId: "abc123")
        } catch FizzyError.usage(let message, _) {
            Issue.record("refused as a usage error: \(message)")
        } catch {
            // Any other verdict on the 302 is the caller's to read: it is not refused.
        }
        #expect(isSameOrigin("HTTPS://FIZZY.DO/a", "https://fizzy.do/b"))
        #expect(isSameOrigin("HTTP://Fizzy.Do:80/a", "http://fizzy.do/b"))
        #expect(!isSameOrigin("HTTPS://FIZZY.DO:8443/a", "https://fizzy.do/b"))
    }

    @Test("An off-origin IPv6 target is named with its host bracketed")
    func bracketsAnIPv6Origin() async throws {
        #expect(HTTPClient.origin(of: URL(string: "http://[::1]:8080/x?sig=1")!) == "http://[::1]:8080")
        #expect(HTTPClient.origin(of: URL(string: "https://[2001:DB8::1]/x")!) == "https://[2001:db8::1]")

        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: "https://fizzy.do"),
            transport: ScriptedRedirect(location: "http://[::1]:8080/collect?sig=1")
        )
        let message = await Self.usageMessage { _ = try await client.boards.get(accountId: "999", boardId: "abc123") }
        #expect(message == "Redirect off the Fizzy origin to http://[::1]:8080 refused")
    }

    /// https to http on the same host is a different origin, so both the redirect
    /// delegate and the client refuse it, before a 307 or 308 could resend the body in
    /// plaintext (basecamp/basecamp-sdk#1178).
    @Test("A redirect down to http is refused")
    func refusesADowngrade() async throws {
        #expect(!isSameOrigin("http://fizzy.do/999/boards", "https://fizzy.do/999/boards"))
        #expect(!isSameOrigin("HTTP://FIZZY.DO/a", "https://fizzy.do/b"))

        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: "https://fizzy.do"),
            transport: ScriptedRedirect(location: "http://fizzy.do/999/boards/abc123?sig=1")
        )
        let message = await Self.usageMessage { _ = try await client.boards.get(accountId: "999", boardId: "abc123") }
        #expect(message == "Redirect off the Fizzy origin to http://fizzy.do refused")
    }

    // MARK: - The ETag cache never answers a redirect's target with the first URL's entry

    final class Hits: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func next() -> Int { lock.withLock { n += 1; return n } }
    }

    /// /999/boards.json answers once with A (ETag "1"), then redirects to
    /// /999/moved.json, which also uses ETag "1" for its own body B and
    /// answers that validator with 304.
    static func cachedThenRedirected() throws -> Listener {
        let hits = Hits()
        return try Listener { head in
            if head.hasPrefix("GET /999/moved.json ") {
                if header("If-None-Match", in: head) == "\"1\"" {
                    return "HTTP/1.1 304 Not Modified\r\nETag: \"1\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                }
                return etagged(#"[{"id":"B"}]"#, link: "</999/moved.json?page=2>; rel=\"next\"")
            }
            return hits.next() == 1
                ? etagged(#"[{"id":"A"}]"#, link: "</999/boards.json?page=2>; rel=\"next\"")
                : found("/999/moved.json")
        }
    }

    static func etagged(_ body: String, link: String) -> String {
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nETag: \"1\"\r\nCache-Control: no-store\r\nLink: \(link)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }

    /// A session with no URLCache of its own, so only the SDK's ETag cache is
    /// in play.
    static func uncachedTransport() -> URLSessionTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSessionTransport(session: URLSession(configuration: configuration))
    }

    static let listBoards = OperationInfo(service: "Boards", operation: "ListBoards", resourceType: "board", isMutation: false)

    static func listRequest(_ origin: String, headers: [String: String] = [:], options: RequestOptions = .init()) -> ExecutorRequest {
        ExecutorRequest(
            operation: listBoards, method: "GET", url: URL(string: "\(origin)/999/boards.json")!,
            headers: ["User-Agent": "redirect-tests/1.0", "Accept": "application/json"].merging(headers) { $1 },
            idempotent: true, requestOptions: options,
            retryPolicy: RetryConfig(maxAttempts: 1, baseDelayMs: 1, backoff: .constant, retryOn: []))
    }

    @Test("A redirected read sends no SDK validator for the first URL, and gets the target's body and Link")
    func aRedirectedReadIsNotAnsweredFromTheFirstURLsEntry() async throws {
        let api = try Self.cachedThenRedirected()
        defer { api.stop() }
        let executor = DefaultExecutor(
            accessToken: "secret", userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin, enableCache: true), transport: Self.uncachedTransport())

        let first = try await executor.execute(Self.listRequest(api.origin))
        #expect(first.body == Data(#"[{"id":"A"}]"#.utf8))

        let second = try await executor.execute(Self.listRequest(api.origin))
        let requests = api.requests
        #expect(requests.count == 3)
        #expect(Self.header("If-None-Match", in: requests[1]) == "\"1\"", "the first URL is revalidated")
        let hop = requests.last ?? ""
        #expect(hop.hasPrefix("GET /999/moved.json "))
        #expect(Self.header("If-None-Match", in: hop) == nil, "the hop carries no validator for the first URL's entry")
        #expect(second.status == 200)
        #expect(second.body == Data(#"[{"id":"B"}]"#.utf8), "the target's body, not the first URL's")
        #expect(second.headers["Link"]?.contains("/999/moved.json?page=2") == true, "the target's Link")
    }

    @Test("A caller's validator still reaches a redirect's target", arguments: [false, true])
    func aCallersValidatorStillReachesTheTarget(viaOptions: Bool) async throws {
        let api = try Self.cachedThenRedirected()
        defer { api.stop() }
        let executor = DefaultExecutor(
            accessToken: "secret", userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin, enableCache: true), transport: Self.uncachedTransport())
        _ = try await executor.execute(Self.listRequest(api.origin))

        let validator = ["If-None-Match": "\"1\""]
        let second = try await executor.execute(Self.listRequest(
            api.origin, headers: validator, options: viaOptions ? RequestOptions(headers: validator) : .init()))
        let hop = api.requests.last ?? ""
        #expect(hop.hasPrefix("GET /999/moved.json "))
        #expect(Self.header("If-None-Match", in: hop) == "\"1\"", "the caller's validator goes to the target")
        #expect(second.status == 304, "the target's 304 is the caller's answer")
        #expect(second.body.isEmpty)
    }

    /// /999/boards.json answers its first `hits` requests as the script says,
    /// /999/away.json always redirects back to it: A -> B -> A.
    static func roundTrip(_ answers: [Int: String], otherwise: String) throws -> Listener {
        let hits = Hits()
        return try Listener { head in
            if head.hasPrefix("GET /999/away.json ") { return found("/999/boards.json") }
            return answers[hits.next()] ?? otherwise
        }
    }

    /// A cache miss from a client call or straight from the default executor.
    static func expectCacheMiss(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected a cache miss")
        } catch let error as FizzyError {
            guard case .cacheMiss = error else { Issue.record("expected a cache miss, got \(error)"); return }
        } catch let error as ExecutorError {
            guard case .cacheMiss = error else { Issue.record("expected a cache miss, got \(error)"); return }
        } catch {
            Issue.record("expected a cache miss, got \(error)")
        }
    }

    @Test("A chain back to the URL requested is a redirect: its ETagged 200 is not stored")
    func aRoundTripRedirectIsNotStored() async throws {
        let api = try Self.roundTrip([1: Self.found("/999/away.json")],
                                     otherwise: Self.etagged(#"[{"id":"A"}]"#, link: "</999/boards.json?page=2>; rel=\"next\""))
        defer { api.stop() }
        let executor = DefaultExecutor(
            accessToken: "secret", userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin, enableCache: true), transport: Self.uncachedTransport())

        let first = try await executor.execute(Self.listRequest(api.origin))
        #expect(first.status == 200)
        #expect(api.requests.count == 3)

        var cacheOnly = RequestOptions()
        cacheOnly[CachePolicy.Key.self] = .cacheOnly
        await Self.expectCacheMiss { _ = try await executor.execute(Self.listRequest(api.origin, options: cacheOnly)) }
        #expect(api.requests.count == 3, "a cache-only read sends nothing")
    }

    @Test("A 304 at the end of a chain back to the URL requested is not answered from the store")
    func aRoundTripRedirectsNotModifiedIsNotAnswered() async throws {
        let api = try Self.roundTrip([
            1: Self.etagged(#"[{"id":"A"}]"#, link: "</999/boards.json?page=2>; rel=\"next\""),
            2: Self.found("/999/away.json"),
        ], otherwise: "HTTP/1.1 304 Not Modified\r\nETag: \"1\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        defer { api.stop() }
        let executor = DefaultExecutor(
            accessToken: "secret", userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin, enableCache: true), transport: Self.uncachedTransport())
        _ = try await executor.execute(Self.listRequest(api.origin))

        let second = try await executor.execute(Self.listRequest(api.origin))
        let requests = api.requests
        try #require(requests.count == 4, "\(requests)")
        #expect(Self.header("If-None-Match", in: requests[3]) == nil, "the hop back carries no SDK validator")
        #expect(second.status == 304, "the 304 is passed on, not answered with the stored body")
        #expect(second.body.isEmpty)
    }

    @Test("A walk's next page reached through a chain back to its own URL is not stored")
    func aRoundTripRedirectOnANextPageIsNotStored() async throws {
        let hits = Hits()
        let api = try Listener { head in
            if head.hasPrefix("GET /999/away.json ") { return Self.found("/999/boards.json?page=2") }
            if head.hasPrefix("GET /999/boards.json?page=2 ") {
                return hits.next() == 1 ? Self.found("/999/away.json") : Self.etagged("[\(Self.board)]", link: "</999/end>; rel=\"prev\"")
            }
            return Self.etagged("[\(Self.board)]", link: "</999/boards.json?page=2>; rel=\"next\"")
        }
        defer { api.stop() }
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("secret"), userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin, enableCache: true), transport: Self.uncachedTransport())
        let boards = try await client.boards.list(accountId: "999")
        #expect(boards.count == 2)
        let sent = api.requests.count
        #expect(sent == 4)

        var cacheOnly = RequestOptions()
        cacheOnly[CachePolicy.Key.self] = .cacheOnly
        await Self.expectCacheMiss { _ = try await client.boards.list(accountId: "999", requestOptions: cacheOnly) }
        #expect(api.requests.count == sent, "a cache-only walk sends nothing")
    }

    /// The default executor waives loopback (the shipped conformance suite
    /// serves from 127.0.0.1 while the executor is configured for the real
    /// API), and a loopback request's redirect to its own origin is handed back
    /// as the response, not refused as off the Fizzy origin. A loopback
    /// request's redirect to another loopback origin is still refused.
    @Test("A default executor for the real API returns a loopback write's same-origin redirect, and refuses another origin's")
    func defaultExecutorOnLoopbackKeepsTheRedirectRule() async throws {
        let other = try Listener { _ in Self.ok(Self.board) }
        defer { other.stop() }
        let api = try Listener { head in
            head.hasPrefix("PATCH /999/boards/abc123 ")
                ? Self.redirect(302, "/999/boards/moved.json", requestId: "req-302")
                : Self.redirect(307, "\(other.origin)/999/boards/moved.json", requestId: "req-307")
        }
        defer { api.stop() }

        let executor = DefaultExecutor(accessToken: "bearer-secret", userAgent: "redirect-tests/1.0")
        func request(_ path: String) -> ExecutorRequest {
            ExecutorRequest(
                operation: OperationInfo(service: "Boards", operation: "UpdateBoard", resourceType: "board", isMutation: true),
                method: "PATCH", url: URL(string: "\(api.origin)\(path)")!,
                headers: ["User-Agent": "redirect-tests/1.0", "Accept": "application/json", "Content-Type": "application/json"],
                body: .data(Data(#"{"name":"Board"}"#.utf8), contentType: "application/json"), idempotent: true)
        }
        let response = try await executor.execute(request("/999/boards/abc123"))
        #expect(response.status == 302)
        #expect(api.requests.count == 1, "followed: \(api.requests)")

        let message = await Self.usageMessage { _ = try await executor.execute(request("/999/boards/away")) }
        #expect(message == "Redirect off the Fizzy origin to \(other.origin) refused")
        #expect(other.requests.isEmpty, "sent to the other origin: \(other.requests)")
    }

    /// The other side of the loopback waiver: a request on the API's own
    /// (non-loopback) origin whose redirect a transport hands back pointing at
    /// loopback is still off the Fizzy origin.
    @Test("A redirect from the API origin to loopback is still refused")
    func redirectFromTheAPIOriginToLoopbackIsRefused() async throws {
        struct HandsBackLoopback: Transport {
            func data(for request: URLRequest) async throws -> (Data, URLResponse) {
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 307, httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "http://127.0.0.1:9/999/boards.json", "X-Request-Id": "req-307"])!
                return (Data(), response)
            }
        }
        let executor = DefaultExecutor(
            accessToken: "bearer-secret", userAgent: "redirect-tests/1.0", transport: HandsBackLoopback())
        let request = ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "CreateBoard", resourceType: "board", isMutation: true),
            method: "POST", url: URL(string: "https://app.fizzy.do/999/boards.json")!,
            headers: ["User-Agent": "redirect-tests/1.0", "Accept": "application/json", "Content-Type": "application/json"],
            body: .data(Data(#"{"name":"Board"}"#.utf8), contentType: "application/json"), idempotent: false)
        let message = await Self.usageMessage { _ = try await executor.execute(request) }
        #expect(message == "Redirect off the Fizzy origin to http://127.0.0.1:9 refused")
    }

    /// A write's unfollowed 3xx is the answer, whatever retry set the caller's
    /// policy lists: resending it would only repeat the write to the URL that
    /// redirected it.
    @Test("A write's same-origin redirect is not retried, even when the retry policy lists its status", arguments: [302, 307])
    func aWritesRedirectIsNotRetried(status: Int) async throws {
        let api = try Listener { _ in Self.redirect(status, "/999/boards/moved", requestId: "req-\(status)") }
        defer { api.stop() }
        let executor = DefaultExecutor(
            accessToken: "bearer-secret", userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: api.origin))
        let request = ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "UpdateBoard", resourceType: "board", isMutation: true),
            method: "PATCH", url: URL(string: "\(api.origin)/999/boards/abc123")!,
            headers: ["User-Agent": "redirect-tests/1.0", "Accept": "application/json", "Content-Type": "application/json"],
            body: .data(Data(#"{"name":"Board"}"#.utf8), contentType: "application/json"), idempotent: true,
            retryPolicy: RetryConfig(maxAttempts: 3, baseDelayMs: 1, backoff: .constant, retryOn: [302, 307]))
        let response = try await executor.execute(request)
        #expect(response.status == status)
        #expect(api.requests.count == 1, "resent: \(api.requests)")
    }

    /// A redirect chain that starts on a loopback origin the default executor
    /// waived stays on that origin: a read hops on it, then a 302 to the
    /// configured API origin is refused, and nothing is sent there. The
    /// transport hands that hop back (it compares each hop with the task's
    /// first request); the client must refuse it, not read it as the answer.
    @Test("A read chain that starts on loopback is refused when it hops to the API origin")
    func aLoopbackChainCannotHopToTheAPIOrigin() async throws {
        let apiOrigin = try Listener { _ in Self.ok(Self.board) }
        defer { apiOrigin.stop() }
        let start = try Listener { head in
            head.hasPrefix("GET /999/boards/start ")
                ? Self.redirect(302, "/999/boards/step", requestId: "req-1")
                : Self.redirect(302, "\(apiOrigin.origin)/999/boards/abc123", requestId: "req-2")
        }
        defer { start.stop() }

        let executor = DefaultExecutor(
            accessToken: "bearer-secret", userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: apiOrigin.origin))
        let request = ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", url: URL(string: "\(start.origin)/999/boards/start")!,
            headers: ["User-Agent": "redirect-tests/1.0", "Accept": "application/json"], idempotent: true)
        let message = await Self.usageMessage { _ = try await executor.execute(request) }
        #expect(message == "Redirect off the Fizzy origin to \(apiOrigin.origin) refused")
        #expect(start.requests.count == 2, "the same-origin hop is followed: \(start.requests)")
        #expect(apiOrigin.requests.isEmpty, "sent to the API origin: \(apiOrigin.requests)")
    }

    /// A POST answered 303 was once followed as a GET chain; a write's redirect
    /// is no longer followed (basecamp-sdk SPEC §13 "Redirect Handling"), so the
    /// default executor returns the 303 itself and sends nothing to its Location.
    @Test("A POST's 303 comes back from the default executor unfollowed")
    func aPostsSeeOtherComesBackUnfollowed() async throws {
        let api = try Listener { head in
            if head.hasPrefix("POST /999/boards.json ") { return "HTTP/1.1 303 See Other\r\nLocation: /999/step\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }
            if head.hasPrefix("GET /999/step ") { return Self.found("/999/final") }
            return Self.ok(Self.board)
        }
        defer { api.stop() }
        let executor = DefaultExecutor(
            accessToken: "secret", userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin), transport: Self.uncachedTransport())
        let body = Data(#"{"board":{"name":"New"}}"#.utf8)
        let response = try await executor.execute(ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "CreateBoard", resourceType: "board", isMutation: true),
            method: "POST", url: URL(string: "\(api.origin)/999/boards.json")!,
            headers: ["User-Agent": "redirect-tests/1.0", "Accept": "application/json", "Content-Type": "application/json"],
            body: .data(body, contentType: "application/json"), idempotent: false))
        #expect(response.status == 303)
        #expect(header(response, "Location") == "/999/step")
        let requests = api.requests
        #expect(requests.count == 1, "followed: \(requests)")
        #expect(requests.first?.hasPrefix("POST /999/boards.json ") == true)
    }

    private func header(_ response: ExecutorResponse, _ name: String) -> String? {
        response.headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}
