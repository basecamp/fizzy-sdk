import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Testing
import Fizzy
@testable import FizzySDKCore
@testable import FizzyUploads

// The two-hop download (README "Downloads"), mirroring Go's download_test.go.
// Both hops run against raw HTTP servers on 127.0.0.1: hop 1 on the client's
// URLSession transport, hop 2 on the SDK's own storage session (the streamed
// path), so a redirect the session would follow, or a credential it would
// carry, reaches a socket the test reads.

/// A server answering its Nth connection with the Nth answer (500 past them),
/// recording each request's head. Every answer closes its connection, so each
/// request rides a connection of its own.
final class DownloadServer: @unchecked Sendable {
    typealias Answer = @Sendable (_ connection: Int32, _ server: RawServer) -> Void
    let raw: RawServer

    init(_ answers: [Answer]) throws {
        raw = try RawServer { connection, index, server in
            guard RawServer.take(connection, server) else { return }
            if index < answers.count {
                answers[index](connection, server)
            } else {
                RawServer.send(connection, DownloadServer.response(500, body: "past the script"))
            }
        }
    }

    var origin: String { raw.origin }
    var heads: [String] { raw.requests }
    func stop() { raw.stop() }

    static func response(_ status: Int, headers: [String: String] = [:], body: String = "") -> String {
        var lines = ["HTTP/1.1 \(status) Status", "Connection: close"]
        if headers.keys.first(where: { $0.lowercased() == "content-length" }) == nil {
            lines.append("Content-Length: \(body.utf8.count)")
        }
        lines += headers.map { "\($0.key): \($0.value)" }
        return lines.joined(separator: "\r\n") + "\r\n\r\n" + body
    }

    static func answer(_ status: Int, headers: [String: String] = [:], body: String = "") -> Answer {
        { connection, _ in RawServer.send(connection, response(status, headers: headers, body: body)) }
    }

    static func redirect(_ location: String, status: Int = 302) -> Answer { answer(status, headers: ["Location": location]) }

    static func file(_ body: String, type: String = "text/plain") -> Answer {
        answer(200, headers: ["Content-Type": type], body: body)
    }

    /// Takes the request and answers nothing until the server stops.
    static let silent: Answer = { _, server in RawServer.hold(server) }
}

/// A request head's header, by name.
func header(_ head: String, _ name: String) -> String? {
    head.split(separator: "\r\n").dropFirst().compactMap { line -> String? in
        let parts = line.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == name.lowercased() else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }.first
}

/// A request head's target: "GET /path?query HTTP/1.1" gives "/path?query".
func target(_ head: String) -> String {
    let line = head.split(separator: "\r\n").first.map(String.init) ?? ""
    let parts = line.split(separator: " ")
    return parts.count > 1 ? String(parts[1]) : ""
}

@Suite("Uploads: the two-hop download", .serialized)
struct DownloadTests {
    static let blobPath = "/999/rails/active_storage/blobs/redirect/eyJfcmFpbHMiOnt9fQ--sig/report.pdf"
    static let secret = "SECRETSIG"

    static func client(
        _ api: DownloadServer, auth: (any AuthStrategy)? = nil, retry: Bool = true, timeout: TimeInterval = 30,
        hooks: (any FizzyHooks)? = nil, stall: TimeInterval? = nil
    ) -> FizzyClient {
        let client = FizzyClient(
            auth: auth ?? BearerAuth(tokenProvider: StaticTokenProvider("SECRET-TOKEN")), userAgent: "download-test/1.0",
            config: FizzyConfig(baseURL: api.origin, enableRetry: retry, timeoutInterval: timeout), hooks: hooks)
        if let stall { client.httpClient.overrideStorageStall(stall) }
        return client
    }

    /// The error `body` threw, failing the test when it threw none.
    static func failure(_ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) async -> (any Error)? {
        do {
            try await body()
            Issue.record("expected an error", sourceLocation: sourceLocation)
            return nil
        } catch {
            return error
        }
    }

    @Test("hop 1 carries the credential and nothing else; hop 2 carries none and streams the file")
    func followsTheRedirectWithoutCredentials() async throws {
        for auth: any AuthStrategy in [BearerAuth(tokenProvider: StaticTokenProvider("SECRET-TOKEN")), CookieAuth(sessionToken: "SECRET-SESSION")] {
            let storage = try DownloadServer([DownloadServer.answer(200, headers: ["Content-Type": "application/pdf"], body: "FILE")])
            defer { storage.stop() }
            let api = try DownloadServer([DownloadServer.redirect(storage.origin + "/k/report.pdf?X-Amz-Signature=\(Self.secret)")])
            defer { api.stop() }
            let hooks = RecordingHooks()
            let result = try await Self.client(api, auth: auth, hooks: hooks).uploads.download(Self.blobPath)
            #expect(try await result.body.data() == Data("FILE".utf8))
            #expect(result.contentType == "application/pdf")
            #expect(result.contentLength == 4)
            #expect(result.filename == "report.pdf")

            let hop1 = try #require(api.heads.first)
            #expect(api.heads.count == 1)
            #expect(target(hop1) == Self.blobPath)
            #expect(header(hop1, "Authorization") != nil || header(hop1, "Cookie") != nil, "\(hop1)")
            #expect(header(hop1, "User-Agent") == "download-test/1.0")
            #expect(header(hop1, "Accept") == nil || header(hop1, "Accept") == "*/*", "no JSON Accept: \(hop1)")
            #expect(header(hop1, "Content-Type") == nil)

            let hop2 = try #require(storage.heads.first)
            #expect(storage.heads.count == 1)
            #expect(target(hop2) == "/k/report.pdf?X-Amz-Signature=\(Self.secret)")
            #expect(header(hop2, "Authorization") == nil, "\(hop2)")
            #expect(header(hop2, "Cookie") == nil, "\(hop2)")
            #expect(header(hop2, "User-Agent") == "download-test/1.0")

            // The hooks see hop 1 as its origin, and never hop 2.
            let events = hooks.events.joined(separator: "\n")
            #expect(events.contains("start GET \(api.origin)"), "\(events)")
            #expect(!events.contains("rails"), "\(events)")
            #expect(!events.contains(storage.origin), "\(events)")
        }
    }

    @Test("an absolute URL is requested on the API's origin, its path and query kept, its fragment dropped")
    func rewritesAnAbsoluteURLToTheAPIOrigin() async throws {
        let api = try DownloadServer([DownloadServer.file("FILE")])
        defer { api.stop() }
        let result = try await Self.client(api).uploads.download("https://elsewhere.example:8443/999/exports/7/download?part=1#top")
        _ = try await result.body.data()
        #expect(api.heads.map(target) == ["/999/exports/7/download?part=1"])
    }

    @Test("an empty, protocol-relative, relative or non-http URL is a usage error before any request")
    func refusesABadURLBeforeAnyRequest() async throws {
        let api = try DownloadServer([])
        defer { api.stop() }
        let client = Self.client(api)
        for raw in ["", "//evil.example/x", "relative/x", "ftp://x.example/y", "mailto:x@example.com", "https:///nohost"] {
            let error = await Self.failure { _ = try await client.uploads.download(raw) }
            guard case .usage? = error as? FizzyError else {
                Issue.record("\(raw.debugDescription): \(String(describing: error))")
                continue
            }
        }
        #expect(api.raw.connections == 0)
    }

    @Test("a 2xx on hop 1 is the file itself")
    func returnsADirectAnswer() async throws {
        let api = try DownloadServer([DownloadServer.file("DIRECT", type: "text/csv")])
        defer { api.stop() }
        let result = try await Self.client(api).uploads.download("/999/exports/notes.csv")
        #expect(try await result.body.data() == Data("DIRECT".utf8))
        #expect(result.contentType == "text/csv")
        #expect(result.contentLength == 6)
        #expect(result.filename == "notes.csv")
    }

    @Test("a redirect to sign in is an auth error, with no hop 2")
    func redirectToSignInIsAnAuthError() async throws {
        for location in ["/session/new", "/session"] {
            let api = try DownloadServer([DownloadServer.redirect(location)])
            defer { api.stop() }
            let error = await Self.failure { _ = try await Self.client(api).uploads.download(Self.blobPath) }
            guard case .auth? = error as? FizzyError else {
                Issue.record("\(location): \(String(describing: error))")
                continue
            }
            #expect(api.heads.count == 1)
        }
    }

    @Test("a same-origin Disk redirect is not followed by the transport with the credential: hop 2 carries none")
    func followsASameOriginDiskRedirectWithoutCredentials() async throws {
        // Under a cookie session too: URLSession drops a hand-set
        // Authorization on a redirect it follows, but keeps a Cookie, so only
        // this catches hop 1's transport following the redirect itself.
        for auth: any AuthStrategy in [BearerAuth(tokenProvider: StaticTokenProvider("SECRET-TOKEN")), CookieAuth(sessionToken: "SECRET-SESSION")] {
            let api = try DownloadServer([
                DownloadServer.redirect("/rails/active_storage/disk/TOKEN/a.png?disposition=attachment"),
                DownloadServer.file("PNG", type: "image/png"),
            ])
            defer { api.stop() }
            let result = try await Self.client(api, auth: auth).uploads.download(Self.blobPath)
            #expect(try await result.body.data() == Data("PNG".utf8))
            let heads = api.heads
            #expect(heads.count == 2)
            #expect(header(heads[0], "Authorization") != nil || header(heads[0], "Cookie") != nil)
            #expect(target(heads[1]) == "/rails/active_storage/disk/TOKEN/a.png?disposition=attachment")
            #expect(header(heads[1], "Authorization") == nil, "\(heads[1])")
            #expect(header(heads[1], "Cookie") == nil, "\(heads[1])")
        }
    }

    @Test("a missing, unparsable, userinfo or plain-HTTP Location is an api error with the redirect's status, rendering none of it")
    func refusesAnUnsafeLocation() async throws {
        let cases: [(String?, Int)] = [
            (nil, 302),
            ("http://evil.example/k?X-Amz-Signature=\(Self.secret)", 302),
            ("https://user:\(Self.secret)@storage.example/k", 307),
            ("https://[::1/k?\(Self.secret)", 303),
            ("ftp://storage.example/k?\(Self.secret)", 301),
        ]
        for (location, status) in cases {
            let api = try DownloadServer([DownloadServer.answer(status, headers: location.map { ["Location": $0] } ?? [:])])
            defer { api.stop() }
            let error = await Self.failure { _ = try await Self.client(api).uploads.download(Self.blobPath) }
            guard let fizzy = error as? FizzyError, case .api(_, let code, _, _, _) = fizzy else {
                Issue.record("\(String(describing: location)): \(String(describing: error))")
                continue
            }
            #expect(code == status)
            #expect(!fizzy.isRetryable)
            let text = rendered(fizzy)
            #expect(!text.contains(Self.secret) && !text.contains("evil.example") && !text.contains("storage.example"), "\(text)")
            #expect(api.heads.count == 1, "never resent")
        }
    }

    @Test("hop 1 is resent on 429, 502, 503 and 504 (Retry-After honoured), never on 500 or a 4xx, and not at all with retry off")
    func hop1RetryPolicy() async throws {
        for status in [429, 502, 503, 504] {
            let storage = try DownloadServer([DownloadServer.file("FILE")])
            defer { storage.stop() }
            let api = try DownloadServer([
                DownloadServer.answer(status, headers: ["Retry-After": "0"]), DownloadServer.redirect(storage.origin + "/k"),
            ])
            defer { api.stop() }
            let hooks = RecordingHooks()
            let result = try await Self.client(api, hooks: hooks).uploads.download(Self.blobPath)
            #expect(try await result.body.data() == Data("FILE".utf8), "\(status)")
            #expect(api.heads.count == 2, "\(status)")
            #expect(hooks.events.filter { $0.hasPrefix("retry") }.count == 1, "\(status)")
        }
        for status in [500, 401, 404] {
            let api = try DownloadServer([DownloadServer.answer(status, body: "{}"), DownloadServer.file("FILE")])
            defer { api.stop() }
            let error = await Self.failure { _ = try await Self.client(api).uploads.download(Self.blobPath) }
            let fizzy = try #require(error as? FizzyError)
            #expect(fizzy.httpStatusCode == status, "\(fizzy)")
            #expect(!fizzy.isRetryable, "\(status) is not retryable")
            #expect(api.heads.count == 1, "\(status) is never resent")
        }
        let api = try DownloadServer([DownloadServer.answer(503, headers: ["Retry-After": "0"]), DownloadServer.file("FILE")])
        defer { api.stop() }
        let error = await Self.failure { _ = try await Self.client(api, retry: false).uploads.download(Self.blobPath) }
        #expect((error as? FizzyError)?.httpStatusCode == 503)
        #expect(api.heads.count == 1)
    }

    @Test("hop 2 follows no redirect and is never resent; a non-2xx is 'download failed with status N', rendering no URL")
    func hop2IsNeverResentAndNeverFollowsARedirect() async throws {
        let beyond = try DownloadServer([DownloadServer.file("ELSEWHERE")])
        defer { beyond.stop() }
        let storage = try DownloadServer([DownloadServer.redirect(beyond.origin + "/elsewhere")])
        defer { storage.stop() }
        let api = try DownloadServer([DownloadServer.redirect(storage.origin + "/k?X-Amz-Signature=\(Self.secret)")])
        defer { api.stop() }
        let error = await Self.failure { _ = try await Self.client(api).uploads.download(Self.blobPath) }
        let fizzy = try #require(error as? FizzyError)
        #expect(fizzy.message == "redirect 302 on the signed download hop is not followed", "\(fizzy)")
        #expect(fizzy.httpStatusCode == 302)
        #expect(!fizzy.isRetryable)
        #expect(beyond.raw.connections == 0, "the redirect was followed")
        #expect(storage.heads.count == 1)

        for status in [503, 403, 404] {
            let storage = try DownloadServer([
                DownloadServer.answer(status, body: "<Error><Url>\(Self.secret)</Url></Error>"), DownloadServer.file("FILE"),
            ])
            defer { storage.stop() }
            let api = try DownloadServer([DownloadServer.redirect(storage.origin + "/k?X-Amz-Signature=\(Self.secret)")])
            defer { api.stop() }
            let error = await Self.failure { _ = try await Self.client(api).uploads.download(Self.blobPath) }
            let fizzy = try #require(error as? FizzyError)
            #expect(fizzy.message == "download failed with status \(status)")
            #expect(fizzy.httpStatusCode == status)
            #expect(!fizzy.isRetryable)
            #expect(!rendered(fizzy).contains(Self.secret))
            #expect(storage.heads.count == 1, "hop 2 is never resent")
        }
    }

    @Test("under an app executor hop 1 is one execute with no JSON headers and no 500 in its policy; an executor that followed the redirect fetched the file")
    func underAnAppExecutor() async throws {
        let storage = try DownloadServer([DownloadServer.file("FILE")])
        defer { storage.stop() }
        let executor = ExecutorTests.AppExecutor { _, _ in
            ExecutorResponse(status: 302, headers: ["Location": storage.origin + "/k"], body: Data())
        }
        let client = try FizzyClient(executor: executor, userAgent: "download-test/1.0", config: FizzyConfig(baseURL: "https://fizzy.do"))
        let result = try await client.uploads.download(Self.blobPath)
        #expect(try await result.body.data() == Data("FILE".utf8))
        let seen = try #require(executor.requests.first)
        #expect(executor.requests.count == 1)
        #expect(seen.method == "GET")
        #expect(seen.url.absoluteString == "https://fizzy.do" + Self.blobPath)
        #expect(seen.header("Accept") == nil && seen.header("Content-Type") == nil, "\(seen.headers)")
        #expect(seen.header("User-Agent") == "download-test/1.0")
        #expect(!seen.retryPolicy.retryOn.contains(500))
        #expect(seen.retryPolicy.retryOn.isSuperset(of: [429, 502, 503, 504]))
        #expect(storage.heads.count == 1)
        #expect(header(storage.heads[0], "Authorization") == nil)

        let following = ExecutorTests.AppExecutor { _, _ in
            ExecutorResponse(status: 200, headers: ["Content-Type": "text/plain"], body: Data("FOLLOWED".utf8))
        }
        let followed = try FizzyClient(executor: following, userAgent: "download-test/1.0", config: FizzyConfig(baseURL: "https://fizzy.do"))
        let file = try await followed.uploads.download(Self.blobPath)
        #expect(try await file.body.data() == Data("FOLLOWED".utf8))
        #expect(following.requests.count == 1)
    }

    @Test("the default executor sends no downloads: a usage error before any request, from it and through a wrapper that rebuilt the request")
    func theDefaultExecutorRefuses() async throws {
        let api = try DownloadServer([DownloadServer.file("FILE"), DownloadServer.file("FILE")])
        defer { api.stop() }
        let config = FizzyConfig(baseURL: api.origin)
        let inner = DefaultExecutor(accessToken: "test-token", userAgent: "download-test/1.0", config: config)
        let executors: [any RequestExecutor] = [inner, RebuildingExecutor(inner: inner)]
        for executor in executors {
            let client = try FizzyClient(executor: executor, userAgent: "download-test/1.0", config: config)
            let error = await Self.failure { _ = try await client.uploads.download(Self.blobPath) }
            let fizzy = try #require(error as? FizzyError)
            guard case .usage(let message, _) = fizzy else {
                Issue.record("\(fizzy)")
                continue
            }
            #expect(message == "The default executor sends no downloads")
            #expect(!fizzy.isRetryable)
        }
        #expect(api.heads.isEmpty, "nothing is sent")
    }

    @Test("a Location that doesn't parse is final, never resent")
    func unparsableLocationIsFinal() async throws {
        let api = try DownloadServer([DownloadServer.redirect("https://[::1/k"), DownloadServer.file("FILE")])
        defer { api.stop() }
        let error = await Self.failure { _ = try await Self.client(api).uploads.download(Self.blobPath) }
        let fizzy = try #require(error as? FizzyError)
        guard case .api(_, 302?, _, _, _) = fizzy else {
            Issue.record("\(fizzy)")
            return
        }
        #expect(!fizzy.isRetryable)
        #expect(api.heads.count == 1)
    }

    @Test("a hop 1 that never answers lapses at the API timeout and is resent; the error names the origin alone")
    func hop1TimeoutAndNetworkErrors() async throws {
        let storage = try DownloadServer([DownloadServer.file("ok")])
        defer { storage.stop() }
        let api = try DownloadServer([DownloadServer.silent, DownloadServer.redirect(storage.origin + "/k")])
        defer { api.stop() }
        let hooks = RecordingHooks()
        let result = try await Self.client(api, timeout: 0.5, hooks: hooks).uploads.download(Self.blobPath)
        _ = try await result.body.data()
        #expect(api.heads.count == 2)
        #expect(hooks.events.filter { $0.hasPrefix("retry") }.count == 1)

        // With retry off, the timeout is the error: retryable, network,
        // naming the origin alone.
        let silent = try DownloadServer([DownloadServer.silent])
        defer { silent.stop() }
        let error = await Self.failure {
            _ = try await Self.client(silent, retry: false, timeout: 0.5).uploads.download(Self.blobPath + "?sig=\(Self.secret)")
        }
        let fizzy = try #require(error as? FizzyError)
        guard case .network = fizzy else {
            Issue.record("\(fizzy)")
            return
        }
        #expect(fizzy.isRetryable)
        let text = rendered(fizzy)
        #expect(!text.contains(Self.secret) && !text.contains("eyJfcmFpbHMi"), "\(text)")

        // A refused connection renders none of the path or query either,
        // in the error or the hooks.
        let closed = try DownloadServer([])
        let gone = closed
        closed.stop()
        let refusedHooks = RecordingHooks()
        let refused = await Self.failure {
            _ = try await Self.client(gone, hooks: refusedHooks).uploads.download(Self.blobPath + "?sig=\(Self.secret)")
        }
        let network = try #require(refused as? FizzyError)
        guard case .network = network else {
            Issue.record("\(network)")
            return
        }
        #expect(refusedHooks.events.contains { $0.hasPrefix("retry") }, "a network error is resent")
        let all = rendered(network) + refusedHooks.events.joined(separator: "\n")
        #expect(!all.contains(Self.secret) && !all.contains("eyJfcmFpbHMi"), "\(all)")
    }

    @Test("hop 2's clock runs only while a read waits: a pause between reads loses nothing, a stalled read fails naming the phase")
    func hop2StallBounds() async throws {
        let stall: TimeInterval = 0.3
        let storage = try DownloadServer([{ connection, server in
            RawServer.send(connection, "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/octet-stream\r\nContent-Length: 100\r\n\r\npartial")
            RawServer.hold(server)
        }])
        defer { storage.stop() }
        let api = try DownloadServer([DownloadServer.redirect(storage.origin + "/k?X-Amz-Signature=\(Self.secret)")])
        defer { api.stop() }
        let result = try await Self.client(api, stall: stall).uploads.download(Self.blobPath)
        defer { result.body.close() }
        #expect(result.contentLength == 100)
        // Time between reads is the caller's.
        try await Task.sleep(nanoseconds: UInt64(3 * stall * 1e9))
        let first = try await result.body.next()
        #expect(first == Data("partial".utf8))
        let start = Date()
        let error = await Self.failure { while try await result.body.next() != nil {} }
        StorageStallTests.expectTimeout(try #require(error), naming: "reading the file from the storage service")
        // The stall is timed from this read, not from the answer: a clock that
        // ran through the pause would have fired already.
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed >= stall * 0.8, "the clock ran while the caller wasn't reading: \(elapsed)")
        #expect(elapsed < 20 * stall)

        // No answer at all fails download itself, naming the wait, once.
        let silent = try DownloadServer([DownloadServer.silent])
        defer { silent.stop() }
        let quiet = try DownloadServer([DownloadServer.redirect(silent.origin + "/k?X-Amz-Signature=\(Self.secret)")])
        defer { quiet.stop() }
        let waited = await Self.failure { _ = try await Self.client(quiet, stall: stall).uploads.download(Self.blobPath) }
        StorageStallTests.expectTimeout(try #require(waited), naming: "waiting for its answer")
        #expect(silent.heads.count == 1)
    }

    @Test("cancelling the reading task mid-body ends the download with CancellationError")
    func cancelledMidBody() async throws {
        let storage = try DownloadServer([{ connection, server in
            RawServer.send(connection, "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/octet-stream\r\n\r\nx")
            RawServer.hold(server)
        }])
        defer { storage.stop() }
        let api = try DownloadServer([DownloadServer.redirect(storage.origin + "/k")])
        defer { api.stop() }
        let result = try await Self.client(api).uploads.download(Self.blobPath)
        defer { result.body.close() }
        #expect(result.contentLength == -1)
        #expect(try await result.body.next() == Data("x".utf8))
        let reader = Task { try await result.body.data() }
        try await Task.sleep(nanoseconds: 50_000_000)
        reader.cancel()
        do {
            _ = try await reader.value
            Issue.record("the read finished")
        } catch {
            #expect(error is CancellationError, "\(error)")
        }
    }

    @Test("the filename never names a directory: an escaped traversal, a bare '..', and a plain name")
    func filenameNeverNamesADirectory() throws {
        let cases = [
            "/1/rails/active_storage/blobs/redirect/s/%2e%2e%2fetc%2fpasswd": "download",
            "/1/rails/active_storage/blobs/redirect/s/a%20b.png": "a b.png",
            "/1/rails/active_storage/blobs/redirect/s/..": "download",
            "/1/x/%2e%2e": "download",
            "/1/x/a%5cb": "download",
            "/1/x/%zz.txt": "%zz.txt",
        ]
        for (path, want) in cases {
            let url = try #require(URL(string: "https://fizzy.do" + path))
            #expect(UploadsService.downloadFilename(url) == want, "\(path)")
        }
    }

    @Test("the filename is the last path segment, percent-decoded, or 'download'")
    func filename() throws {
        let cases = [
            "/1/rails/active_storage/blobs/redirect/s/a%20b.png?disposition=attachment": "a b.png",
            "/": "download",
            "https://x/y/": "y",
            "/1/export.zip": "export.zip",
        ]
        for (raw, want) in cases {
            let url = try UploadsService.downloadTarget(raw, baseURL: "https://fizzy.do")
            #expect(UploadsService.downloadFilename(url) == want, "\(raw)")
        }
    }
}

#if !canImport(FoundationNetworking)
@Suite("Downloads: the streamed hop's flow control")
struct StreamingFlowControlTests {
    /// A data task that records each suspend and resume, and can hold its
    /// first suspend open: URLSession applying a suspend late, after the
    /// buffer has already drained.
    final class GatedTask: URLSessionDataTask, @unchecked Sendable {
        let calls = Locked<[String]>([])
        let started = DispatchSemaphore(value: 0)
        let suspending = DispatchSemaphore(value: 0)
        let letSuspend = DispatchSemaphore(value: 0)
        private let gate = Locked(true)

        @available(macOS, deprecated: 10.15)
        @available(iOS, deprecated: 13.0)
        override init() { super.init() }

        override func resume() {
            calls.set(calls.get() + ["resume"])
            started.signal()
        }

        override func suspend() {
            if gate.get() {
                gate.set(false)
                suspending.signal()
                letSuspend.wait()
            }
            calls.set(calls.get() + ["suspend"])
        }

        override func cancel() { calls.set(calls.get() + ["cancel"]) }
    }

    /// A session whose one data task is the gated one.
    final class GatedSession: URLSession, @unchecked Sendable {
        let task: GatedTask
        @available(macOS, deprecated: 10.15)
        @available(iOS, deprecated: 13.0)
        init(_ task: GatedTask) {
            self.task = task
            super.init()
        }
        override func dataTask(with request: URLRequest) -> URLSessionDataTask { task }
    }

    static func wait(_ semaphore: DispatchSemaphore) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                semaphore.wait()
                continuation.resume()
            }
        }
    }

    @available(macOS, deprecated: 10.15)
    @available(iOS, deprecated: 13.0)
    @Test("a read that drains the buffer while a suspend is landing leaves the task running")
    func drainDuringSuspendLeavesTaskRunning() async throws {
        let task = GatedTask()
        let session = GatedSession(task)
        let url = try #require(URL(string: "https://storage.example/blob"))
        let watchdog = StorageWatchdog(limit: 60, connectLimit: nil, expected: 0, observesSends: false, phase: .connecting)
        let download = StreamingDownload(watchdog: watchdog, origin: "https://storage.example")
        defer { download.close() }

        let answered = Task { try await download.start(session: session, request: URLRequest(url: url)) }
        await Self.wait(task.started)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:]))
        download.urlSession(session, dataTask: task, didReceive: response) { _ in }
        _ = try await answered.value

        // A chunk past the high-water mark: the delegate decides to suspend,
        // and URLSession is slow to apply it.
        let received = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            download.urlSession(session, dataTask: task, didReceive: Data(count: StreamingDownload.highWater))
            received.signal()
        }
        await Self.wait(task.suspending)

        // The caller reads it all, under the low-water mark, before the
        // suspend lands. The read's resume waits behind that suspend, so the
        // read may not finish until the suspend is let through.
        let read = Task { try await download.next() }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.letSuspend.signal()
        let chunk = try await read.value
        await Self.wait(received)

        #expect(chunk?.count == StreamingDownload.highWater)
        #expect(task.calls.get() == ["resume", "suspend", "resume"], "the task must end running: \(task.calls.get())")
    }

    @available(macOS, deprecated: 10.15)
    @available(iOS, deprecated: 13.0)
    @Test("a second read while one waits is refused, and the first still gets the data")
    func secondPendingReadIsRefused() async throws {
        let task = GatedTask()
        let session = GatedSession(task)
        let url = try #require(URL(string: "https://storage.example/blob"))
        let watchdog = StorageWatchdog(limit: 60, connectLimit: nil, expected: 0, observesSends: false, phase: .connecting)
        let download = StreamingDownload(watchdog: watchdog, origin: "https://storage.example")
        defer { download.close() }

        let answered = Task { try await download.start(session: session, request: URLRequest(url: url)) }
        await Self.wait(task.started)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:]))
        download.urlSession(session, dataTask: task, didReceive: response) { _ in }
        _ = try await answered.value

        // The buffer is empty: the first read waits for the network.
        let first = Task { try await download.next() }
        try await Task.sleep(nanoseconds: 300_000_000)

        // A second read must not take the first's place: it is refused at
        // once. (Before the fix it took the first's place and waited.)
        let secondResult = Locked<Result<Data?, any Error>?>(nil)
        Task {
            do { secondResult.set(.success(try await download.next())) } catch { secondResult.set(.failure(error)) }
        }
        try await Self.settle { secondResult.get() != nil }
        let refused: Bool
        if case .failure(FizzyError.usage(let message, _))? = secondResult.get() {
            refused = message.contains("one read at a time")
        } else {
            refused = false
        }
        #expect(refused, "the second read must fail with a usage error at once: \(String(describing: secondResult.get()))")

        // Data arrives: the first read, still waiting, gets it. Bounded, since
        // a first read that lost its place is never woken.
        let firstResult = Locked<Data??>(nil)
        Task { firstResult.set(.some(try? await first.value)) }
        download.urlSession(session, dataTask: task, didReceive: Data([1, 2, 3]))
        try await Self.settle { firstResult.get() != nil }
        #expect(firstResult.get() == .some(Data([1, 2, 3])), "the first read must get the data: \(String(describing: firstResult.get()))")
    }

    @available(macOS, deprecated: 10.15)
    @available(iOS, deprecated: 13.0)
    @Test("a read started as the first is woken never takes its chunk")
    func aReadAtTheWakeNeverTakesTheChunk() async throws {
        let url = try #require(URL(string: "https://storage.example/blob"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:]))
        for round in 0..<300 {
            let task = GatedTask()
            let session = GatedSession(task)
            let watchdog = StorageWatchdog(limit: 60, connectLimit: nil, expected: 0, observesSends: false, phase: .connecting)
            let download = StreamingDownload(watchdog: watchdog, origin: "https://storage.example")
            defer { download.close() }
            let answered = Task { try await download.start(session: session, request: URLRequest(url: url)) }
            await Self.wait(task.started)
            download.urlSession(session, dataTask: task, didReceive: response) { _ in }
            _ = try await answered.value

            let first = Task { try await download.next() }
            try await Task.sleep(nanoseconds: 2_000_000)
            // The chunk that wakes the first read, and a second read racing
            // it to the buffer.
            download.urlSession(session, dataTask: task, didReceive: Data([1]))
            let second = Task { try await download.next() }
            try await Task.sleep(nanoseconds: 1_000_000)
            download.urlSession(session, dataTask: task, didReceive: Data([2]))

            let got = try await first.value
            let late: Data?
            do { late = try await second.value } catch FizzyError.usage { late = nil }
            #expect(got == Data([1]), "round \(round): the first read got \(String(describing: got))")
            #expect(late == nil || late == Data([2]), "round \(round): the second read got \(String(describing: late))")
        }
    }

    /// Polls `done` for up to two seconds.
    static func settle(_ done: () -> Bool) async throws {
        for _ in 0..<40 where !done() { try await Task.sleep(nanoseconds: 50_000_000) }
    }
}
#endif

/// A transport of the app's own, implementing `data(for:)` alone: it never
/// sees the SDK's no-redirect policy, so it answers as it likes.
final class ScriptedDownloadTransport: Transport, @unchecked Sendable {
    typealias Script = @Sendable (URLRequest) -> (Data, HTTPURLResponse)
    private let script: Script
    private let storage: (any Transport)?
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }

    init(storage: (any Transport)? = nil, _ script: @escaping Script) {
        self.script = script
        self.storage = storage
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { _calls += 1 }
        return script(request)
    }

    var storageTransport: any Transport { storage ?? StorageTransport.shared }

    static func answer(
        _ url: URL, _ status: Int, headers: [String: String] = [:], body: Data = Data()
    ) -> (Data, HTTPURLResponse) {
        (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }
}

/// A transport of the app's own that throws one error on every request.
final class ThrowingDownloadTransport: Transport, @unchecked Sendable {
    private let error: any Error
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }

    init(_ error: any Error) { self.error = error }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { _calls += 1 }
        throw error
    }

    var storageTransport: any Transport { StorageTransport.shared }
}

@Suite("Uploads: the download over transports that answer their own way", .serialized)
struct DownloadTransportTests {
    static let base = "https://fizzy.example.test"

    static func client(_ transport: any Transport) -> FizzyClient {
        FizzyClient(
            auth: BearerAuth(tokenProvider: StaticTokenProvider("SECRET-TOKEN")), userAgent: "download-test/1.0",
            config: FizzyConfig(baseURL: base), transport: transport)
    }

    /// "FILE", gzipped (`printf FILE | gzip -n`): 24 bytes on the wire.
    static let gzippedFile: [UInt8] = [
        31, 139, 8, 0, 0, 0, 0, 0, 0, 3, 115, 243, 244, 113, 5, 0, 164, 219, 10, 186, 4, 0, 0, 0,
    ]

    static func sendBytes(_ connection: Int32, _ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            #if canImport(Darwin)
            let count = bytes[offset...].withUnsafeBytes { Darwin.send(connection, $0.baseAddress, $0.count, 0) }
            #else
            let count = bytes[offset...].withUnsafeBytes { Glibc.send(connection, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            #endif
            guard count > 0 else { return }
            offset += count
        }
    }

    @Test("a typed error a transport throws on hop 1 follows the status rule a returned answer does")
    func aTypedStatusErrorFollowsHop1sStatusRule() async throws {
        for (status, retryable, resent) in [(500, false, false), (501, true, false), (503, true, true)] {
            let transport = ThrowingDownloadTransport(
                FizzyError.api(message: "boom", httpStatus: status, hint: nil, requestId: nil, retryable: true))
            let error = await DownloadTests.failure {
                _ = try await Self.client(transport).uploads.download(DownloadTests.blobPath)
            }
            guard let fizzy = error as? FizzyError, case .api = fizzy else {
                Issue.record("\(status): \(String(describing: error))")
                continue
            }
            #expect(fizzy.httpStatusCode == status)
            #expect(fizzy.isRetryable == retryable, "\(status)")
            #expect(resent ? transport.calls > 1 : transport.calls == 1, "\(status): \(transport.calls) calls")
        }
    }

    @Test("a transport that followed hop 1's redirect is a usage error naming no URL past its origin, and is not resent")
    func refusesAFollowedRedirect() async throws {
        for landed in [
            "/rails/active_storage/disk/PATHTOKEN/a.png?disposition=attachment&sig=SECRETSIG",
            "/session/new?SECRETSIG",
        ] {
            let transport = ScriptedDownloadTransport { request in
                ScriptedDownloadTransport.answer(
                    URL(string: Self.base + landed)!, 200, headers: ["Content-Type": "text/html"],
                    body: Data("<html>sign in</html>".utf8))
            }
            let error = await DownloadTests.failure {
                _ = try await Self.client(transport).uploads.download(DownloadTests.blobPath)
            }
            guard let fizzy = error as? FizzyError, case .usage = fizzy else {
                Issue.record("\(landed): \(String(describing: error))")
                continue
            }
            let text = rendered(fizzy)
            #expect(fizzy.message.contains("followed the download's redirect (answered from another URL on \(Self.base))"), "\(fizzy.message)")
            #expect(!text.contains("SECRETSIG") && !text.contains("PATHTOKEN") && !text.contains("/session")
                && !text.contains("active_storage"), "\(text)")
            #expect(transport.calls == 1, "never resent")
        }
    }

    @Test("a transport that followed hop 1's redirect off the origin is named by both origins")
    func namesBothOrigins() async throws {
        let transport = ScriptedDownloadTransport { _ in
            ScriptedDownloadTransport.answer(URL(string: "https://storage.example.test/k?sig=SECRETSIG")!, 200)
        }
        let error = await DownloadTests.failure {
            _ = try await Self.client(transport).uploads.download(DownloadTests.blobPath)
        }
        let fizzy = try #require(error as? FizzyError)
        #expect(fizzy.message.contains("answered from https://storage.example.test, not \(Self.base)"), "\(fizzy.message)")
        #expect(!rendered(fizzy).contains("SECRETSIG"))
    }

    @Test("a URL with no path, answered by URLSession from '/', is not taken for a followed redirect")
    func acceptsAPathlessURL() async throws {
        let api = try DownloadServer([DownloadServer.file("ROOT")])
        defer { api.stop() }
        let result = try await DownloadTests.client(api).uploads.download(api.origin)
        #expect(try await result.body.data() == Data("ROOT".utf8))
    }

    @Test("a transport that hands hop 1's 2xx back from the URL it was sent to still delivers the file")
    func acceptsAnUnredirectedAnswer() async throws {
        let transport = ScriptedDownloadTransport { request in
            ScriptedDownloadTransport.answer(request.url!, 200, body: Data("DIRECT".utf8))
        }
        let result = try await Self.client(transport).uploads.download("/999/exports/notes.csv")
        #expect(try await result.body.data() == Data("DIRECT".utf8))
    }

    @Test("a Retry-After no sleep can hold hands the answer back at once instead of trapping or waiting")
    func handsBackAnUnsleepableRetryAfter() async throws {
        let api = try DownloadServer([
            DownloadServer.answer(503, headers: ["Retry-After": "99999999999999999"]), DownloadServer.file("FILE"),
        ])
        defer { api.stop() }
        let hooks = RecordingHooks()
        let error = await DownloadTests.failure {
            _ = try await DownloadTests.client(api, hooks: hooks).uploads.download(DownloadTests.blobPath)
        }
        #expect((error as? FizzyError)?.httpStatusCode == 503, "\(String(describing: error))")
        #expect(api.heads.count == 1)
        #expect(hooks.events.filter { $0.hasPrefix("retry") }.isEmpty, "no retry announced")
    }

    @Test("sleepNanoseconds converts what a UInt64 holds and refuses the rest")
    func sleepNanosecondsBounds() {
        #expect(HTTPClient.sleepNanoseconds(0) == 0)
        #expect(HTTPClient.sleepNanoseconds(1.5) == 1_500_000_000)
        #expect(HTTPClient.sleepNanoseconds(99_999_999_999_999_999) == nil)
        #expect(HTTPClient.sleepNanoseconds(.infinity) == nil)
        #expect(HTTPClient.sleepNanoseconds(.nan) == nil)
        #expect(HTTPClient.sleepNanoseconds(-1) == nil)
    }

    @Test("a gzip answer on hop 1 reports the decoded bytes' length, not its compressed Content-Length")
    func gzipHop1ReportsTheBytesHeld() async throws {
        let api = try DownloadServer([{ connection, _ in
            let head = [
                "HTTP/1.1 200 OK", "Connection: close", "Content-Type: text/plain", "Content-Encoding: gzip",
                "Content-Length: \(Self.gzippedFile.count)",
            ].joined(separator: "\r\n") + "\r\n\r\n"
            Self.sendBytes(connection, Array(head.utf8) + Self.gzippedFile)
        }])
        defer { api.stop() }
        let result = try await DownloadTests.client(api).uploads.download("/999/exports/notes.txt")
        let data = try await result.body.data()
        #expect(data == Data("FILE".utf8))
        #expect(result.contentLength == Int64(data.count))
    }

    @Test("a body read whole reports the bytes it holds, on hop 1 and on hop 2 over an app's storage transport")
    func bufferedResultsReportTheBytesHeld() async throws {
        // What Foundation hands back for a gzip answer: the decoded bytes
        // with the compressed Content-Length still on the response.
        let decoded = ["Content-Type": "text/plain", "Content-Encoding": "gzip", "Content-Length": "24"]
        let direct = ScriptedDownloadTransport { request in
            ScriptedDownloadTransport.answer(request.url!, 200, headers: decoded, body: Data("FILE".utf8))
        }
        let hop1 = try await Self.client(direct).uploads.download("/999/exports/notes.txt")
        #expect(hop1.contentLength == 4)

        let storage = ScriptedDownloadTransport { request in
            ScriptedDownloadTransport.answer(request.url!, 200, headers: decoded, body: Data("FILE".utf8))
        }
        let redirecting = ScriptedDownloadTransport(storage: storage) { request in
            ScriptedDownloadTransport.answer(
                request.url!, 302, headers: ["Location": "https://storage.example.test/k/notes.txt?sig=S"])
        }
        let hop2 = try await Self.client(redirecting).uploads.download("/999/exports/notes.txt")
        #expect(try await hop2.body.data() == Data("FILE".utf8))
        #expect(hop2.contentLength == 4)
        #expect(storage.calls == 1)
    }
}

/// Hands the default executor a request of its own making, copied field by field.
private struct RebuildingExecutor: RequestExecutor {
    let inner: DefaultExecutor

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        var headers = request.headers
        headers["X-Trace"] = "1"
        return try await inner.execute(ExecutorRequest(
            operation: request.operation, method: request.method, url: request.url, headers: headers,
            body: request.body, idempotent: request.idempotent, requestOptions: request.requestOptions,
            retryPolicy: request.retryPolicy, skipAuth: request.skipAuth))
    }
}
