import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Fizzy
@testable import FizzySDKCore
@testable import FizzyUploads
@testable import FizzyExecutorConformance

// The one-call upload (README "Uploads"): hash, create, validate the answer,
// PUT to storage. The storage hop must carry no client credential and never
// render its URL past the origin.

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

/// The create's answer, pointing the PUT at `url`.
func directUploadAnswer(
    url: String, headers: [String: String] = ["Content-Type": "text/plain", "Content-MD5": "u5DT3gEmPtJ7lZyy7/An+Q=="],
    signedId: String = "signed-1", sgid: String = "sgid-1", filename: String = "a.txt",
    contentType: String = "text/plain", byteSize: Int = 12
) -> String {
    let object: [String: Any] = [
        "id": "blob-1", "key": "k1", "filename": filename, "content_type": contentType, "byte_size": byteSize,
        "checksum": "u5DT3gEmPtJ7lZyy7/An+Q==", "signed_id": signedId, "attachable_sgid": sgid,
        "direct_upload": ["url": url, "headers": headers],
    ]
    let data = try! JSONSerialization.data(withJSONObject: object)
    return String(decoding: data, as: UTF8.self)
}

/// A wire that answers the create on the API transport and the PUT on its
/// storage transport, recording which carried each request and the bytes sent.
final class UploadWire: Transport, @unchecked Sendable {
    struct Sent {
        let via: String
        let request: URLRequest
        let body: Data
    }

    enum StorageReply {
        case status(Int, headers: [String: String] = [:], answeredAt: URL? = nil)
        /// As a storage service checks the PUT: 204 when the body's MD5 is
        /// `expected` (the create's Content-MD5 header when nil, as S3 checks
        /// it; the checksum signed into the URL, as the Disk service does),
        /// else 422.
        case verify(expected: String? = nil)
        /// Answered whatever the body stream did, even when it failed.
        case regardless(Int, headers: [String: String] = [:])
        /// Reads the body once (one read call), then answers: a transport
        /// that stops reading mid-body.
        case readOnce(Int, headers: [String: String] = [:])
        case fail(any Error)
    }

    private let lock = NSLock()
    private var sentRequests: [Sent] = []
    let createStatus: Int
    let createBody: String
    let storageReplies: @Sendable (Int) -> StorageReply

    init(createStatus: Int = 200, createBody: String, storage: @escaping @Sendable (Int) -> StorageReply = { _ in .status(204) }) {
        self.createStatus = createStatus
        self.createBody = createBody
        self.storageReplies = storage
    }

    var sent: [Sent] { lock.withLock { sentRequests } }
    var puts: [Sent] { sent.filter { $0.request.httpMethod == "PUT" } }

    /// Records the request and the body it sent; returns false when its body
    /// stream failed.
    @discardableResult
    func record(_ via: String, _ request: URLRequest) -> Bool {
        var body = request.httpBody ?? Data()
        var whole = true
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count < 0 { whole = false }
                if count <= 0 { break }
                body.append(contentsOf: buffer[0..<count])
            }
            stream.close()
        }
        lock.withLock { sentRequests.append(Sent(via: via, request: request, body: body)) }
        return whole
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        record("api", request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: createStatus, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!
        return (Data(createBody.utf8), response)
    }

    var storageTransport: any Transport { StorageSide(wire: self) }

    struct StorageSide: Transport {
        let wire: UploadWire
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let attempt = wire.lock.withLock { wire.sentRequests.filter { $0.via == "storage" }.count } + 1
            let reply = wire.storageReplies(attempt)
            if case .readOnce(let status, let headers) = reply {
                var body = Data()
                if let stream = request.httpBodyStream {
                    stream.open()
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count > 0 { body.append(contentsOf: buffer[0..<count]) }
                    stream.close()
                }
                wire.lock.withLock { wire.sentRequests.append(Sent(via: "storage", request: request, body: body)) }
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
            }
            // A body stream that fails fails the send, as URLSession reports
            // it: a network error.
            let whole = wire.record("storage", request)
            if case .regardless(let status, let headers) = reply {
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
            }
            guard whole else { throw URLError(.networkConnectionLost) }
            switch reply {
            case .regardless, .readOnce:
                fatalError("answered above")
            case .verify(let expected):
                var hasher = ContentMD5()
                hasher.update(wire.puts.last?.body ?? Data())
                let matches = hasher.finalize() == (expected ?? request.value(forHTTPHeaderField: "Content-MD5"))
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: matches ? 204 : 422, httpVersion: nil, headerFields: [:])!)
            case .fail(let error):
                throw error
            case .status(let status, let headers, let answeredAt):
                let response = HTTPURLResponse(
                    url: answeredAt ?? request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
                // A body that echoes the URL, as a storage service's XML error can.
                return (Data("<Error><Url>\(request.url!.absoluteString)</Url></Error>".utf8), response)
            }
        }
    }
}

final class RecordingHooks: FizzyHooks, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    var events: [String] { lock.withLock { seen } }

    private func note(_ line: String) { lock.withLock { seen.append(line) } }

    func onOperationStart(_ info: OperationInfo) { note("op-start \(info)") }
    func onOperationEnd(_ info: OperationInfo, result: OperationResult) { note("op-end \(info) \(result)") }
    func onRequestStart(_ info: RequestInfo) { note("start \(info.method) \(info.url)") }
    func onRequestEnd(_ info: RequestInfo, result: RequestResult) { note("end \(info.method) \(info.url) \(result)") }
    func onRetry(_ info: RequestInfo, attempt: Int, error: any Error, delaySeconds: TimeInterval) {
        note("retry \(info.method) \(info.url) \(error)")
    }
}

/// Everything an error can render: what a log line or crash report would carry.
func rendered(_ error: any Error) -> String {
    var parts = ["\(error)", String(reflecting: error), error.localizedDescription]
    if let fizzy = error as? FizzyError { parts += [fizzy.message, fizzy.hint ?? ""] }
    var mirror = ""
    dump(error, to: &mirror)
    parts.append(mirror)
    return parts.joined(separator: "\n")
}

let secretURL = "https://storage.example.test/rails/active_storage/disk/PATHTOKEN/a.txt?X-Amz-Signature=SECRETSIG"

@Suite("Content-MD5")
struct ContentMD5Tests {
    struct Vector {
        let name: String
        let input: Data
        let expected: String
    }

    static func vectors() throws -> [Vector] {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("conformance/vectors/content-md5.json"))
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try #require(root["cases"] as? [[String: Any]])
        return try cases.map { item in
            let input: Data
            if let utf8 = item["utf8"] as? String {
                input = Data(utf8.utf8)
            } else {
                let repeated = try #require(item["repeat"] as? [String: Any])
                let byte = try #require((repeated["byte"] as? String)?.utf8.first)
                input = Data(repeating: byte, count: try #require(repeated["count"] as? Int))
            }
            return Vector(name: try #require(item["name"] as? String), input: input, expected: try #require(item["contentMD5"] as? String))
        }
    }

    @Test("every vector, whole, a byte at a time, and in chunks of 7 then 64 then the rest")
    func vectorsThreeWays() throws {
        let all = try Self.vectors()
        #expect(all.count == 20)
        for vector in all {
            var whole = ContentMD5()
            whole.update(vector.input)
            #expect(whole.finalize() == vector.expected, "whole: \(vector.name)")

            var bytewise = ContentMD5()
            for byte in vector.input { bytewise.update(Data([byte])) }
            #expect(bytewise.finalize() == vector.expected, "byte at a time: \(vector.name)")

            var chunked = ContentMD5()
            var rest = vector.input[...]
            for size in [7, 64] {
                let piece = rest.prefix(size)
                chunked.update(Data(piece))
                rest = rest.dropFirst(piece.count)
            }
            chunked.update(Data(rest))
            #expect(chunked.finalize() == vector.expected, "chunks: \(vector.name)")
        }
    }

    @Test("a stream is hashed in pieces to the same digest, and a short one is refused")
    func streamHash() throws {
        let input = Data(repeating: 0x61, count: 200_000)
        var whole = ContentMD5()
        whole.update(input)
        #expect(try UploadsService.hash(InputStream(data: input), length: 200_000, what: "x") == whole.finalize())
        #expect(throws: FizzyError.self) {
            _ = try UploadsService.hash(InputStream(data: input), length: 200_001, what: "x")
        }
    }
}

@Suite("Uploads: the one-call upload")
struct UploadsUploadTests {
    static let hello = Data("hello upload".utf8)

    static func client(
        _ wire: UploadWire, retry: Bool = false, hooks: (any FizzyHooks)? = nil, auth: (any AuthStrategy)? = nil
    ) -> FizzyClient {
        FizzyClient(
            auth: auth ?? BearerAuth(tokenProvider: StaticTokenProvider("SECRET-TOKEN")), userAgent: "upload-test/1.0",
            config: FizzyConfig(baseURL: "https://fizzy.do", enableRetry: retry), hooks: hooks, transport: wire)
    }

    @Test("happy path: create carries the blob, the PUT goes to the storage transport with exactly the answered headers")
    func happyPath() async throws {
        let wire = UploadWire(createBody: directUploadAnswer(
            url: "https://storage.example.test/up?sig=1",
            headers: ["Content-Type": "text/plain", "Content-MD5": "u5DT3gEmPtJ7lZyy7/An+Q==",
                      "Content-Disposition": "inline", "Host": "evil.test", "content-length": "999",
                      "Transfer-Encoding": "chunked", "Connection": "keep-alive", "x-amz-meta-k": "v"]))
        let file = try await Self.client(wire).uploads.upload(
            accountId: "999", .data(Self.hello), filename: "a.txt")

        #expect(file == UploadedFile(signedId: "signed-1", attachableSgid: "sgid-1", filename: "a.txt", contentType: "text/plain", byteSize: 12))
        let sent = wire.sent
        #expect(sent.map(\.via) == ["api", "storage"])
        let create = sent[0]
        #expect(create.request.httpMethod == "POST")
        #expect(create.request.url?.path == "/999/rails/active_storage/direct_uploads")
        let blob = try #require((JSONSerialization.jsonObject(with: create.body) as? [String: Any])?["blob"] as? [String: Any])
        #expect(blob["checksum"] as? String == "u5DT3gEmPtJ7lZyy7/An+Q==")
        #expect(blob["byte_size"] as? Int == 12)
        #expect(blob["content_type"] as? String == "text/plain")
        #expect(blob["filename"] as? String == "a.txt")

        let put = sent[1]
        #expect(put.request.httpMethod == "PUT")
        #expect(put.request.url?.absoluteString == "https://storage.example.test/up?sig=1")
        #expect(put.body == Self.hello)
        #expect(put.request.allHTTPHeaderFields == [
            "Content-Type": "text/plain", "Content-MD5": "u5DT3gEmPtJ7lZyy7/An+Q==",
            "Content-Disposition": "inline", "x-amz-meta-k": "v",
            "Content-Length": "12", "User-Agent": "upload-test/1.0",
        ])
        #expect(put.request.httpShouldHandleCookies == false)
    }

    @Test("same-origin storage URL: no Authorization, Cookie or caller header on the PUT, under bearer and cookie auth")
    func noCredentialsSameOrigin() async throws {
        for auth: any AuthStrategy in [BearerAuth(tokenProvider: StaticTokenProvider("SECRET-TOKEN")), CookieAuth(sessionToken: "SECRET-SESSION")] {
            let wire = UploadWire(createBody: directUploadAnswer(url: "https://fizzy.do/rails/active_storage/disk/TOKEN/a.txt"))
            _ = try await Self.client(wire, auth: auth).uploads.upload(
                accountId: "999", .data(Self.hello), filename: "a.txt",
                requestOptions: RequestOptions(headers: ["X-Caller": "CALLER-SECRET"]) { request in
                    request.setValue("CONFIGURED", forHTTPHeaderField: "X-Configured")
                })
            let create = try #require(wire.sent.first)
            let carried = create.request.value(forHTTPHeaderField: "Authorization") ?? create.request.value(forHTTPHeaderField: "Cookie")
            #expect(carried != nil, "the create carries the client's credential")
            #expect(create.request.value(forHTTPHeaderField: "X-Caller") == "CALLER-SECRET")
            let put = try #require(wire.puts.first)
            #expect(put.via == "storage")
            let names = Set((put.request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
            #expect(names == ["content-type", "content-md5", "content-length", "user-agent"])
        }
    }

    @Test("an app executor sends the create only; the PUT rides the storage transport given")
    func appExecutor() async throws {
        struct Answering: RequestExecutor {
            let log: UploadWire
            func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
                _ = log.record("executor", URLRequest(url: request.url))
                return ExecutorResponse(status: 200, headers: ["Content-Type": "application/json"],
                    body: Data(directUploadAnswer(url: "https://fizzy.do/rails/active_storage/disk/TOKEN/a.txt").utf8))
            }
        }
        let wire = UploadWire(createBody: "")
        let client = try FizzyClient(
            executor: Answering(log: wire), userAgent: "upload-test/1.0",
            config: FizzyConfig(baseURL: "https://fizzy.do", enableRetry: false), storageTransport: wire.storageTransport)
        _ = try await client.uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
        #expect(wire.sent.map(\.via) == ["executor", "storage"])
    }

    @Test("an empty file uploads with Content-Length 0")
    func emptyFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let empty = dir.appendingPathComponent("empty.txt")
        try Data().write(to: empty)
        let wire = UploadWire(createBody: directUploadAnswer(url: "https://storage.example.test/up", byteSize: 0))
        let file = try await Self.client(wire).uploads.upload(accountId: "999", file: empty)
        #expect(file.byteSize == 0)
        let blob = try #require((JSONSerialization.jsonObject(with: wire.sent[0].body) as? [String: Any])?["blob"] as? [String: Any])
        #expect(blob["checksum"] as? String == "1B2M2Y8AsgTpgAmY7PhCfg==")
        #expect(blob["filename"] as? String == "empty.txt")
        #expect(wire.puts.first?.request.value(forHTTPHeaderField: "Content-Length") == "0")
        #expect(wire.puts.first?.body == Data())
    }

    @Test("a 503 with Retry-After 0 is resent with identical bytes and headers, for every source")
    func retryResendsIdentically() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("a.txt")
        try Self.hello.write(to: path)
        let sources: [UploadsService.UploadSource] = [
            .data(Self.hello), .file(path), .stream(length: 12, open: { InputStream(data: UploadsUploadTests.hello) }),
        ]
        for source in sources {
            let wire = UploadWire(createBody: directUploadAnswer(url: "https://storage.example.test/up?sig=1")) { attempt in
                attempt < 3 ? .status(attempt == 1 ? 503 : 429, headers: ["Retry-After": "0"]) : .status(204)
            }
            let progress = ProgressLog()
            _ = try await Self.client(wire, retry: true).uploads.upload(
                accountId: "999", source, filename: "a.txt", progress: { progress.add($0, $1) })
            let puts = wire.puts
            #expect(puts.count == 3)
            #expect(Set(puts.map(\.body)) == [Self.hello])
            #expect(Set(puts.map { $0.request.allHTTPHeaderFields ?? [:] }).count == 1)
            #expect(puts.allSatisfy { $0.request.value(forHTTPHeaderField: "Content-Length") == "12" })
            #expect(wire.sent.filter { $0.via == "api" }.count == 1, "the create is never resent")
            #expect(progress.values.filter { $0 == 0 }.count == 2, "progress restarts at 0 on each resend")
            #expect(progress.values.last == 12)
        }
    }

    @Test("a network error is resent; retry disabled means exactly one PUT")
    func networkRetryAndDisabled() async throws {
        let failing = UploadWire(createBody: directUploadAnswer(url: secretURL)) { attempt in
            attempt == 1 ? .fail(URLError(.networkConnectionLost, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: secretURL)!])) : .status(200)
        }
        _ = try await Self.client(failing, retry: true).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
        #expect(failing.puts.count == 2)

        let once = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in .status(503, headers: ["Retry-After": "0"]) }
        await #expect(throws: FizzyError.self) {
            _ = try await Self.client(once, retry: false).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
        }
        #expect(once.puts.count == 1)

        let exhausted = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in .status(503, headers: ["Retry-After": "0"]) }
        await #expect(throws: FizzyError.self) {
            _ = try await Self.client(exhausted, retry: true).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
        }
        #expect(exhausted.puts.count == 3)
    }

    @Test("statuses map with the upload's hints, and no error renders the URL past its origin")
    func statusHintsAndRedaction() async throws {
        let cases: [(Int, String?)] = [
            (403, UploadsService.storageHints[403]), (404, UploadsService.storageHints[404]),
            (422, UploadsService.storageHints[422]), (500, nil), (307, "Start a new upload"),
        ]
        for (status, hint) in cases {
            let hooks = RecordingHooks()
            let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in
                .status(status, headers: ["Location": "https://elsewhere.test/x"])
            }
            do {
                _ = try await Self.client(wire, hooks: hooks).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
                Issue.record("\(status) should fail")
            } catch let error as FizzyError {
                #expect(error.httpStatusCode == status)
                if let hint { #expect(error.hint == hint, "\(status)") }
                let text = rendered(error)
                #expect(!text.contains("SECRETSIG") && !text.contains("PATHTOKEN"), "\(status): \(text)")
                #expect(text.contains("storage") || status == 307)
            }
            #expect(wire.puts.count == 1, "never followed, never resent")
            #expect(!hooks.events.joined().contains("SECRETSIG"))
            #expect(!hooks.events.joined().contains("PATHTOKEN"))
            #expect(hooks.events.filter { $0.hasPrefix("start ") } == ["start POST https://fizzy.do/999/rails/active_storage/direct_uploads"])
        }
        #expect(UploadsService.storageHints[403] == "The storage service refused the upload: its URL has expired, or the request didn't match the size, type or checksum it was made for. Start a new upload.")
        #expect(UploadsService.storageHints[404] == "The upload's URL has expired or was never valid. Start a new upload.")
        #expect(UploadsService.storageHints[422] == "The file sent didn't match the size, type or checksum its upload was created with.")
    }

    @Test("a network error and a foreign answering URL render only the origin")
    func networkErrorRedacted() async throws {
        let failing = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in
            .fail(URLError(.timedOut, userInfo: [
                NSURLErrorFailingURLErrorKey: URL(string: secretURL)!,
                NSURLErrorFailingURLStringErrorKey: secretURL,
                NSLocalizedDescriptionKey: "timed out at \(secretURL)",
            ]))
        }
        do {
            _ = try await Self.client(failing).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
            Issue.record("should fail")
        } catch {
            let text = rendered(error)
            #expect(!text.contains("SECRETSIG") && !text.contains("PATHTOKEN"), "\(text)")
            #expect(text.contains("https://storage.example.test"))
        }

        let redirected = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in
            .status(200, answeredAt: URL(string: "https://elsewhere.test/rails/active_storage/disk/OTHER?sig=OTHERSIG")!)
        }
        do {
            _ = try await Self.client(redirected).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
            Issue.record("an answer from another URL is not this upload's")
        } catch let error as FizzyError {
            guard case .api = error else { Issue.record("\(error)"); return }
            #expect(!rendered(error).contains("OTHERSIG"))
        }
    }

    @Test("the create's answer is checked before any PUT")
    func answerValidation() async throws {
        let refused: [(String, String, String, String)] = [
            // url, signed_id, sgid, expected code
            ("", "s", "g", "api"),
            ("https://s.test/u", "", "g", "api"),
            ("https://s.test/u", "s", "", "api"),
            ("http://storage.example.test/up?sig=SECRETSIG", "s", "g", "usage"),
            ("https://user:pass@storage.example.test/up?sig=SECRETSIG", "s", "g", "usage"),
            ("https://SECRETSIG@storage.example.test/up", "s", "g", "usage"),
            ("ftp://storage.example.test/up?sig=SECRETSIG", "s", "g", "usage"),
            ("/relative/up?sig=SECRETSIG", "s", "g", "usage"),
        ]
        for (url, signed, sgid, code) in refused {
            let wire = UploadWire(createBody: directUploadAnswer(url: url, signedId: signed, sgid: sgid))
            do {
                _ = try await Self.client(wire).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
                Issue.record("\(url) should be refused")
            } catch let error as FizzyError {
                switch (error, code) {
                case (.api, "api"), (.usage, "usage"): break
                default: Issue.record("\(url): \(error)")
                }
                if url.hasPrefix("http:") { #expect(error.message.contains("direct_upload.url")) }
                #expect(!rendered(error).contains("SECRETSIG"), "\(url)")
                #expect(!rendered(error).contains("pass"), "\(url)")
            }
            #expect(wire.puts.isEmpty)
            #expect(wire.sent.count == 1)
        }
    }

    @Test("plain http to a loopback storage host follows the base URL's policy; allowInsecure opens it")
    func plainHTTPPolicy() async throws {
        let loop = UploadWire(createBody: directUploadAnswer(url: "http://127.0.0.1:9/up"))
        _ = try await Self.client(loop).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
        #expect(loop.puts.count == 1)

        let insecure = UploadWire(createBody: directUploadAnswer(url: "http://storage.example.test/up"))
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("t"), userAgent: "u",
            config: FizzyConfig(baseURL: "https://fizzy.do", enableRetry: false, allowInsecure: true), transport: insecure)
        _ = try await client.uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
        #expect(insecure.puts.count == 1)
    }

    @Test("plain http to a listed development host is sent; to an unlisted host it is refused before any PUT")
    func plainHTTPDevelopmentHosts() async throws {
        let devHost = "fizzy.10.0.1.1.nip.io"
        func client(_ wire: UploadWire) -> FizzyClient {
            FizzyClient(
                tokenProvider: StaticTokenProvider("t"), userAgent: "u",
                config: FizzyConfig(baseURL: "http://\(devHost):3006", enableRetry: false, developmentHTTPHosts: [devHost]),
                transport: wire)
        }

        let listed = UploadWire(createBody: directUploadAnswer(
            url: "http://\(devHost):3006/rails/active_storage/disk/TOKEN/a.txt"))
        _ = try await client(listed).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
        #expect(listed.puts.count == 1)
        #expect(listed.puts.first?.via == "storage")

        let unlisted = UploadWire(createBody: directUploadAnswer(url: "http://storage.example.test/up?sig=SECRETSIG"))
        do {
            _ = try await client(unlisted).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
            Issue.record("plain http to an unlisted host should be refused")
        } catch let error as FizzyError {
            guard case .usage = error else { Issue.record("\(error)"); return }
            #expect(error.message.contains("direct_upload.url"))
            #expect(!rendered(error).contains("SECRETSIG"))
        }
        #expect(unlisted.puts.isEmpty)
        #expect(unlisted.sent.count == 1)
    }

    @Test("a one-shot or already-opened stream, a short stream, and a missing filename are refused before any request")
    func refusedBeforeRequests() async throws {
        nonisolated(unsafe) let oneShot = InputStream(data: Self.hello)
        let opened: @Sendable () -> InputStream = {
            let stream = InputStream(data: UploadsUploadTests.hello)
            stream.open()
            return stream
        }
        nonisolated(unsafe) var calls = 0
        let secondOpened: @Sendable () -> InputStream = {
            calls += 1
            return calls == 1 ? InputStream(data: UploadsUploadTests.hello) : opened()
        }
        let refused: [(UploadsService.UploadSource, String)] = [
            (.stream(length: 12, open: { oneShot }), "a.txt"),
            (.stream(length: 12, open: opened), "a.txt"),
            (.stream(length: 12, open: secondOpened), "a.txt"),
            (.stream(length: 13, open: { InputStream(data: UploadsUploadTests.hello) }), "a.txt"),
            (.stream(length: -1, open: { InputStream(data: UploadsUploadTests.hello) }), "a.txt"),
            (.stream(length: 12, open: { throw URLError(.cannotOpenFile) }), "a.txt"),
            (.data(Self.hello), ""),
            (.file(URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)")), "a.txt"),
            (.file(FileManager.default.temporaryDirectory), "a.txt"),
        ]
        for (source, filename) in refused {
            let wire = UploadWire(createBody: directUploadAnswer(url: "https://storage.example.test/up"))
            do {
                _ = try await Self.client(wire).uploads.upload(accountId: "999", source, filename: filename)
                Issue.record("\(source) should be refused")
            } catch let error as FizzyError {
                guard case .usage = error else { Issue.record("\(error)"); continue }
            }
            #expect(wire.sent.isEmpty, "\(source)")
        }
    }

    @Test("the content type defaults by extension, an empty one is unset, and the answer's fields win over what was sent")
    func contentTypesAndFallbacks() async throws {
        #expect(UploadsService.contentType(forFilename: "a.PNG") == "image/png")
        #expect(UploadsService.contentType(forFilename: "a.unknownext123") == "application/octet-stream")
        #expect(UploadsService.contentType(forFilename: "noext") == "application/octet-stream")

        let wire = UploadWire(createBody: directUploadAnswer(url: "https://s.test/u", filename: "", contentType: ""))
        let file = try await Self.client(wire).uploads.upload(
            accountId: "999", .data(Self.hello), filename: "pic.png", contentType: "")
        #expect(file.filename == "pic.png")
        #expect(file.contentType == "image/png")
        let blob = try #require((JSONSerialization.jsonObject(with: wire.sent[0].body) as? [String: Any])?["blob"] as? [String: Any])
        #expect(blob["content_type"] as? String == "image/png")
    }

    @Test("richTextTag escapes by scalar and adds a caption only when given")
    func richTextTag() {
        let file = UploadedFile(signedId: "s", attachableSgid: "a\"b<c>&'d", filename: "f", contentType: "t", byteSize: 1)
        #expect(file.richTextTag == "<action-text-attachment sgid=\"a&quot;b&lt;c&gt;&amp;&#39;d\"></action-text-attachment>")
        #expect(file.richTextTag(caption: "x\"\u{301}y") == "<action-text-attachment sgid=\"a&quot;b&lt;c&gt;&amp;&#39;d\" caption=\"x&quot;\u{301}y\"></action-text-attachment>")
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Int64] = []
    var values: [Int64] { lock.withLock { seen } }
    func add(_ sent: Int64, _ total: Int64) { lock.withLock { seen.append(sent) } }
}

@Suite("Uploads: review hardening")
struct UploadsHardeningTests {
    static let hello = UploadsUploadTests.hello

    @Test("a send whose bytes differ from the hashed ones: storage refuses other bytes, a longer source is cut, a short one is a usage error; none resent")
    func changedBytes() async throws {
        let cases: [(String, @Sendable (Int) -> Data)] = [
            ("same length, other bytes", { $0 == 1 ? UploadsHardeningTests.hello : Data("hello UPLOAD".utf8) }),
            ("longer", { $0 == 1 ? UploadsHardeningTests.hello : Data("hello upload!".utf8) }),
            ("shorter", { $0 == 1 ? UploadsHardeningTests.hello : Data("hello".utf8) }),
        ]
        for (name, bytes) in cases {
            let calls = ProgressLog()
            let source = UploadsService.UploadSource.stream(length: 12, open: {
                calls.add(1, 1)
                return InputStream(data: bytes(calls.values.count))
            })
            let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in .verify() }
            do {
                let file = try await UploadsUploadTests.client(wire, retry: true).uploads.upload(accountId: "999", source, filename: "a.txt")
                #expect(name == "longer", "\(name): should fail, got \(file)")
                #expect(wire.puts.first?.body == UploadsHardeningTests.hello, "longer: exactly the 12 bytes hashed")
            } catch let error as FizzyError {
                switch (name, error) {
                case ("same length, other bytes", .validation(_, let status, let hint, _, _)):
                    #expect(status == 422)
                    #expect(hint == UploadsService.storageHints[422])
                    #expect(wire.puts.first?.body == Data("hello UPLOAD".utf8), "the whole body was sent")
                    #expect(!rendered(error).contains("SECRETSIG"))
                case ("shorter", .usage):
                    #expect(error.message.contains("changed after it was hashed"))
                default:
                    Issue.record("\(name): \(error)")
                }
            }
            #expect(wire.puts.count == 1, "\(name): not resent")
            #expect(calls.values.count == 3, "\(name) opens: hashed, probed, then one send")
        }
    }

    @Test("a source that fails a read while it is sent is a usage error, not resent, though the transport reports a network error")
    func readErrorNotResent() async throws {
        let calls = ProgressLog()
        let source = UploadsService.UploadSource.stream(length: 12, open: {
            calls.add(1, 1)
            return calls.values.count < 3 ? InputStream(data: UploadsHardeningTests.hello) : FailingInputStream(UploadsHardeningTests.hello, failAfter: 5)
        })
        let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in .status(204) }
        do {
            _ = try await UploadsUploadTests.client(wire, retry: true).uploads.upload(accountId: "999", source, filename: "a.txt")
            Issue.record("should fail")
        } catch let error as FizzyError {
            guard case .usage = error else { Issue.record("\(error)"); return }
            #expect(error.message.contains("could not be read"))
            #expect(!error.isRetryable)
        }
        #expect(wire.puts.count == 1, "not resent")
        #expect(calls.values.count == 3)

        // A storage answer to the failed body (a 503 asking for a resend) is
        // the source failure all the same: not resent.
        let shortCalls = ProgressLog()
        let short = UploadsService.UploadSource.stream(length: 12, open: {
            shortCalls.add(1, 1)
            return InputStream(data: shortCalls.values.count < 3 ? UploadsHardeningTests.hello : Data("hello".utf8))
        })
        let answering = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in .regardless(503, headers: ["Retry-After": "0"]) }
        do {
            _ = try await UploadsUploadTests.client(answering, retry: true).uploads.upload(accountId: "999", short, filename: "a.txt")
            Issue.record("should fail")
        } catch let error as FizzyError {
            guard case .usage = error else { Issue.record("\(error)"); return }
            #expect(error.message.contains("changed after it was hashed"))
        }
        #expect(answering.puts.count == 1, "not resent")
    }

    @Test("a short source read once (5 of 12 bytes, then the end) and answered 503 is a usage error, sent once")
    func shortReadOnceThen503NotResent() async throws {
        let calls = ProgressLog()
        let source = UploadsService.UploadSource.stream(length: 12, open: {
            calls.add(1, 1)
            return InputStream(data: calls.values.count < 3 ? UploadsHardeningTests.hello : Data("hello".utf8))
        })
        let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in .readOnce(503, headers: ["Retry-After": "0"]) }
        do {
            _ = try await UploadsUploadTests.client(wire, retry: true).uploads.upload(accountId: "999", source, filename: "a.txt")
            Issue.record("should fail")
        } catch let error as FizzyError {
            guard case .usage = error else { Issue.record("\(error)"); return }
            #expect(error.message.contains("changed after it was hashed"))
            #expect(error.message.contains("5 of 12"))
        }
        #expect(wire.puts.count == 1, "not resent")
        #expect(wire.puts.first?.body == Data("hello".utf8), "the one read got the 5 bytes")
    }

    @Test("a whole source longer than one read, answered 503 after one read, is resent and succeeds")
    func partialReadThen503Resends() async throws {
        let bytes = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0) })
        let source = UploadsService.UploadSource.stream(length: Int64(bytes.count), open: { InputStream(data: bytes) })
        let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { attempt in
            attempt == 1 ? .readOnce(503, headers: ["Retry-After": "0"]) : .status(204)
        }
        _ = try await UploadsUploadTests.client(wire, retry: true).uploads.upload(accountId: "999", source, filename: "a.bin")
        #expect(wire.puts.count == 2, "resent after the 503")
        #expect(wire.puts.last?.body == bytes, "the resend carried the whole source")
    }

    @Test("on the wire, storage refusing a changed stream (422) is the error, sent once; a failing read is not resent")
    func changedBytesOnTheWire() async throws {
        // A storage host that checks the body against its Content-MD5, as S3
        // does, and answers 422 as the Disk service does.
        let server = try LoopbackServer { request in
            let host = request.header("Host") ?? "127.0.0.1"
            if request.method == "POST" {
                // The create's checksum is the Content-MD5 the PUT must carry.
                let checksum = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])
                    .flatMap { $0["blob"] as? [String: Any] }?["checksum"] as? String ?? ""
                let body = directUploadAnswer(
                    url: "http://\(host)/rails/active_storage/disk/TOKEN/s.bin?sig=SECRETSIG",
                    headers: ["Content-Type": "application/octet-stream", "Content-MD5": checksum])
                return .respond(status: 200, headers: [("Content-Type", "application/json")], body: Data(body.utf8))
            }
            var hasher = ContentMD5()
            hasher.update(request.body)
            let matches = hasher.finalize() == request.header("Content-MD5")
            return .respond(status: matches ? 204 : 422, headers: [], body: Data())
        }
        defer { server.stop() }
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("t"), userAgent: "wire/1.0",
            config: FizzyConfig(baseURL: server.baseURL, enableRetry: true))
        let big = Data(repeating: 0x61, count: 12)
        // The control: the bytes hashed pass storage's check.
        _ = try await client.uploads.upload(accountId: "999", .data(big), filename: "s.bin")
        #expect(server.requests.filter { $0.method == "PUT" }.count == 1)
        var changed = big
        changed[11] = 0x62
        let other = changed
        let calls = ProgressLog()
        let source = UploadsService.UploadSource.stream(length: Int64(big.count), open: {
            calls.add(1, 1)
            return InputStream(data: calls.values.count == 1 ? big : other)
        })
        do {
            _ = try await client.uploads.upload(accountId: "999", source, filename: "s.bin")
            Issue.record("a changed body should be refused")
        } catch let error as FizzyError {
            guard case .validation(_, let status, let hint, _, _) = error else { Issue.record("\(error)"); return }
            #expect(status == 422)
            #expect(hint == UploadsService.storageHints[422])
            #expect(!rendered(error).contains("SECRETSIG"))
        }
        #expect(server.requests.filter { $0.method == "PUT" }.count == 2, "not resent")

        let reads = ProgressLog()
        let failing = UploadsService.UploadSource.stream(length: 300_000, open: {
            reads.add(1, 1)
            let bytes = Data(repeating: 0x61, count: 300_000)
            return reads.values.count < 3 ? InputStream(data: bytes) : FailingInputStream(bytes, failAfter: 100_000)
        })
        do {
            _ = try await client.uploads.upload(accountId: "999", failing, filename: "s.bin")
            Issue.record("a failing read should fail the upload")
        } catch let error as FizzyError {
            guard case .usage = error else { Issue.record("\(error)"); return }
            #expect(error.message.contains("could not be read"))
        }
        #expect(reads.values.count == 3, "opens: hashed, probed, then one send, not resent")
    }

    @Test("a create answer the SDK can't read fails with fixed text, keeping the signed URL out")
    func unreadableAnswer() async throws {
        let bodies = [
            #"{"signed_id":"s","attachable_sgid":"g","filename":"a.txt","content_type":"text/plain","byte_size":12,"checksum":"x","direct_upload":{"url":"https://s.test/u?sig=SECRETSIG","headers":5}}"#,
            #"{"direct_upload":{"url":"https://s.test/u?sig=SECRETSIG"#,
        ]
        for body in bodies {
            let hooks = RecordingHooks()
            let wire = UploadWire(createBody: body)
            do {
                _ = try await UploadsUploadTests.client(wire, hooks: hooks).uploads.upload(
                    accountId: "999", .data(Self.hello), filename: "a.txt")
                Issue.record("should fail")
            } catch let error as FizzyError {
                guard case .api = error else { Issue.record("\(error)"); continue }
                #expect(!rendered(error).contains("SECRETSIG"))
            }
            #expect(!hooks.events.joined(separator: "\n").contains("SECRETSIG"), "\(hooks.events)")
            #expect(wire.puts.isEmpty)
        }
    }

    @Test("a storage transport's own error text never passes through")
    func transportErrorText() async throws {
        struct Leaky: Error, CustomStringConvertible {
            var description: String { "failed at \(secretURL)" }
        }
        let thrown: [any Error] = [
            FizzyError.api(message: "PUT \(secretURL)", httpStatus: 500, hint: secretURL, requestId: "SECRETSIG"),
            FizzyError.network(message: "PUT \(secretURL)", cause: URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: secretURL)!])),
            FizzyError.usage(message: secretURL, hint: nil),
            Leaky(),
            NSError(domain: "Custom", code: 7, userInfo: [NSLocalizedDescriptionKey: secretURL]),
        ]
        for error in thrown {
            let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in .fail(error) }
            do {
                _ = try await UploadsUploadTests.client(wire).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
                Issue.record("should fail")
            } catch {
                let text = rendered(error)
                #expect(!text.contains("SECRETSIG") && !text.contains("PATHTOKEN"), "\(text)")
            }
        }
    }

    @Test("a storage answer's headers and body stay out of the error")
    func answerHeadersDropped() async throws {
        let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in
            .status(403, headers: ["X-Request-Id": "SECRETSIG"])
        }
        do {
            _ = try await UploadsUploadTests.client(wire).uploads.upload(accountId: "999", .data(Self.hello), filename: "a.txt")
            Issue.record("should fail")
        } catch {
            #expect(!rendered(error).contains("SECRETSIG"))
        }
    }

    @Test("decode requires the request's method be PUT and its encoded path and query be the upload's")
    func decodeStrictness() async throws {
        let (dir, path) = try PreparedUploadTests.file()
        defer { try? FileManager.default.removeItem(at: dir) }
        let encoded = "https://Storage.Example.TEST:443/disk/TOK/a%2Fb.txt?sig=a%2Bb"
        let wire = UploadWire(createBody: directUploadAnswer(url: encoded))
        let prepared = try await UploadsUploadTests.client(wire).uploads.prepareUpload(accountId: "999", file: path)
        let ok = HTTPURLResponse(url: prepared.url, statusCode: 204, httpVersion: nil, headerFields: [:])!
        #expect(try prepared.decode(response: ok, request: prepared.urlRequest) == prepared.uploadedFile)

        var get = prepared.urlRequest
        get.httpMethod = "GET"
        #expect(throws: FizzyError.self) { _ = try prepared.decode(response: ok, request: get) }
        #expect(throws: FizzyError.self) {
            _ = try prepared.decode(response: ok, request: URLRequest(url: prepared.url))  // GET by default
        }
        for other in ["https://storage.example.test/disk/TOK/a/b.txt?sig=a%2Bb", "https://storage.example.test/disk/TOK/a%2Fb.txt?sig=a+b"] {
            var put = URLRequest(url: URL(string: other)!)
            put.httpMethod = "PUT"
            #expect(throws: FizzyError.self, "\(other)") { _ = try prepared.decode(response: ok, request: put) }
        }
        // Origin case and the default port are canonical.
        var canonical = URLRequest(url: URL(string: "https://storage.example.test/disk/TOK/a%2Fb.txt?sig=a%2Bb")!)
        canonical.httpMethod = "put"
        let answered = HTTPURLResponse(url: canonical.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        #expect(try prepared.decode(response: answered, request: canonical) == prepared.uploadedFile)
    }

    @Test("a Disk-style answer with no Content-MD5 header: the prepared checksum is kept, and storage refuses a changed file")
    func diskStylePrepared() async throws {
        let (dir, path) = try PreparedUploadTests.file()
        defer { try? FileManager.default.removeItem(at: dir) }
        // The Disk service checks the bytes against the checksum signed into
        // its URL's token, and answers 422 when they differ.
        let wire = UploadWire(createBody: directUploadAnswer(
            url: "https://fizzy.do/rails/active_storage/disk/TOKEN/a.txt", headers: ["Content-Type": "text/plain"])) { _ in
            .verify(expected: "u5DT3gEmPtJ7lZyy7/An+Q==")
        }
        let client = UploadsUploadTests.client(wire, retry: true)
        let prepared = try await client.uploads.prepareUpload(accountId: "999", file: path)
        #expect(prepared.headers.keys.contains { $0.lowercased() == "content-md5" } == false)
        #expect(prepared.contentMD5 == "u5DT3gEmPtJ7lZyy7/An+Q==")
        #expect(try PreparedUpload(serialized: try prepared.serialized()).contentMD5 == prepared.contentMD5)

        try Data("hello UPLOAD".utf8).write(to: path)
        do {
            _ = try await client.uploads.sendPreparedUpload(prepared)
            Issue.record("a same-size edit should be refused")
        } catch let error as FizzyError {
            guard case .validation(_, 422, let hint, _, _) = error else { Issue.record("\(error)"); return }
            #expect(hint == UploadsService.storageHints[422])
        }
        #expect(wire.puts.count == 1, "not resent")

        try UploadsUploadTests.hello.write(to: path)
        #expect(try await client.uploads.sendPreparedUpload(prepared) == prepared.uploadedFile)
        #expect(wire.puts.last?.body == UploadsUploadTests.hello)
    }

    @Test("sendPreparedUpload of a file whose bytes changed at the same size: storage's 422 is the error, not resent")
    func preparedChangedBytes() async throws {
        let (dir, path) = try PreparedUploadTests.file()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wire = UploadWire(createBody: directUploadAnswer(url: secretURL)) { _ in .verify() }
        let client = UploadsUploadTests.client(wire, retry: true)
        let prepared = try await client.uploads.prepareUpload(accountId: "999", file: path)
        try Data("hello UPLOAD".utf8).write(to: path)
        do {
            _ = try await client.uploads.sendPreparedUpload(prepared)
            Issue.record("should be refused")
        } catch let error as FizzyError {
            guard case .validation(_, 422, let hint, _, _) = error else { Issue.record("\(error)"); return }
            #expect(hint == UploadsService.storageHints[422])
        }
        #expect(wire.puts.count == 1)
        #expect(wire.puts.first?.body == Data("hello UPLOAD".utf8))
    }
}

@Suite("Uploads: prepared uploads")
struct PreparedUploadTests {
    static func file() throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("a.txt")
        try UploadsUploadTests.hello.write(to: path)
        return (dir, path)
    }

    @Test("prepare makes one request and returns the PUT unsent; its renderings redact the URL")
    func prepare() async throws {
        let (dir, path) = try Self.file()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wire = UploadWire(createBody: directUploadAnswer(url: secretURL))
        let client = UploadsUploadTests.client(wire)
        let prepared = try await client.uploads.prepareUpload(accountId: "999", file: path)
        #expect(wire.sent.count == 1)
        #expect(prepared.url.absoluteString == secretURL)
        #expect(prepared.byteSize == 12)
        #expect(prepared.fileURL == path)
        #expect(prepared.headers["Content-Length"] == "12")
        #expect(prepared.headers["User-Agent"] == "upload-test/1.0")
        #expect(prepared.headers["Authorization"] == nil)
        let request = prepared.urlRequest
        #expect(request.httpMethod == "PUT")
        #expect(request.value(forHTTPHeaderField: "Content-MD5") == "u5DT3gEmPtJ7lZyy7/An+Q==")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpShouldHandleCookies == false)

        var dumped = ""
        dump(prepared, to: &dumped)
        for text in [prepared.description, String(reflecting: prepared), "\(prepared)", dumped] {
            #expect(!text.contains("SECRETSIG") && !text.contains("PATHTOKEN"), "\(text)")
            #expect(text.contains("https://storage.example.test"))
        }

        let restored = try PreparedUpload(serialized: try prepared.serialized())
        #expect(restored == prepared)
        #expect(throws: FizzyError.self) { _ = try PreparedUpload(serialized: "{}") }
        let future = try prepared.serialized().replacingOccurrences(of: "\"formatVersion\":2", with: "\"formatVersion\":1")
        #expect(throws: FizzyError.self) { _ = try PreparedUpload(serialized: future) }
    }

    @Test("decode takes a 2xx from the prepared URL only")
    func decode() async throws {
        let (dir, path) = try Self.file()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wire = UploadWire(createBody: directUploadAnswer(url: secretURL))
        let prepared = try await UploadsUploadTests.client(wire).uploads.prepareUpload(accountId: "999", file: path)
        func response(_ status: Int, at url: String = secretURL) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: url)!, statusCode: status, httpVersion: nil, headerFields: [:])!
        }
        #expect(try prepared.decode(response: response(204), request: prepared.urlRequest) == prepared.uploadedFile)
        #expect(throws: FizzyError.self) {
            _ = try prepared.decode(response: response(200, at: "https://elsewhere.test/x"), request: prepared.urlRequest)
        }
        #expect(throws: FizzyError.self) {
            _ = try prepared.decode(response: response(200), request: URLRequest(url: URL(string: "https://other.test/")!))
        }
        #expect(throws: FizzyError.self) { _ = try prepared.decode(response: nil, request: prepared.urlRequest) }
        do {
            _ = try prepared.decode(response: response(403), request: prepared.urlRequest)
            Issue.record("403 should fail")
        } catch let error as FizzyError {
            guard case .forbidden = error else { Issue.record("\(error)"); return }
            #expect(error.hint == UploadsService.storageHints[403])
            #expect(!rendered(error).contains("SECRETSIG"))
        }
    }

    @Test("sendPreparedUpload sends under the composite's rules and refuses a changed file")
    func send() async throws {
        let (dir, path) = try Self.file()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wire = UploadWire(createBody: directUploadAnswer(url: secretURL))
        let client = UploadsUploadTests.client(wire)
        let prepared = try await client.uploads.prepareUpload(accountId: "999", file: path)
        let file = try await client.uploads.sendPreparedUpload(prepared)
        #expect(file == prepared.uploadedFile)
        let put = try #require(wire.puts.first)
        #expect(put.via == "storage")
        #expect(put.body == UploadsUploadTests.hello)
        #expect(put.request.allHTTPHeaderFields == prepared.headers)

        try Data("hello upload!".utf8).write(to: path)
        await #expect(throws: FizzyError.self) { _ = try await client.uploads.sendPreparedUpload(prepared) }
        #expect(wire.puts.count == 1)
    }

    @Test("DirectUploadRedirects refuses a redirect of any PUT, and only of a PUT")
    func redirects() {
        var put = URLRequest(url: URL(string: secretURL)!)
        put.httpMethod = "PUT"
        let next = URLRequest(url: URL(string: "https://elsewhere.test/")!)
        #expect(DirectUploadRedirects.request(next, redirectedFrom: put) == nil)
        #expect(DirectUploadRedirects.refusesRedirect(of: put))
        let get = URLRequest(url: URL(string: "https://fizzy.do/x")!)
        #expect(DirectUploadRedirects.request(next, redirectedFrom: get) == next)
    }
}

/// The storage hop on a real socket, through the SDK's own storage transport.
@Suite("Uploads on the wire", .serialized)
struct UploadsWireTests {
    /// Answers the create with a Disk-style URL on its own origin, the PUT with
    /// 204, or a redirect when the PUT's path says so.
    static func server() throws -> LoopbackServer {
        try LoopbackServer { request in
            let host = request.header("Host") ?? "127.0.0.1"
            if request.method == "POST" {
                let name = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])
                    .flatMap { $0["blob"] as? [String: Any] }?["filename"] as? String ?? "a.txt"
                let body = directUploadAnswer(url: "http://\(host)/rails/active_storage/disk/TOKEN/\(name)?sig=SECRETSIG")
                return .respond(status: 200, headers: [("Content-Type", "application/json")], body: Data(body.utf8))
            }
            if request.path.hasSuffix("redirect.txt") {
                return .respond(status: 307, headers: [("Location", "http://\(host)/elsewhere")], body: Data())
            }
            return .respond(status: 204, headers: [], body: Data())
        }
    }

    static func check(_ put: LoopbackServer.Request, length: Int) {
        #expect(put.method == "PUT")
        #expect(put.header("Authorization") == nil)
        #expect(put.header("Cookie") == nil)
        #expect(put.header("X-Caller") == nil)
        #expect(put.header("Content-Length") == String(length))
        #expect(put.header("Transfer-Encoding") == nil)
        #expect(put.header("Content-MD5") != nil)
        #expect(put.body.count == length)
    }

    @Test("bearer, cookie and executor clients: the PUT on the API's own origin carries no credential and an exact length")
    func noCredentialsOnTheWire() async throws {
        let server = try Self.server()
        defer { server.stop() }
        let config = FizzyConfig(baseURL: server.baseURL, enableRetry: false)
        struct Executor: RequestExecutor {
            func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
                var urlRequest = URLRequest(url: request.url)
                urlRequest.httpMethod = request.method
                for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
                urlRequest.setValue("Bearer EXECUTOR-TOKEN", forHTTPHeaderField: "Authorization")
                urlRequest.httpBody = try request.body?.readAll()
                let (data, response) = try await URLSession.shared.data(for: urlRequest)
                let http = response as! HTTPURLResponse
                return ExecutorResponse(status: http.statusCode, headers: http.allHeaderFields as? [String: String] ?? [:], body: data)
            }
        }
        let clients = [
            FizzyClient(tokenProvider: StaticTokenProvider("SECRET-TOKEN"), userAgent: "wire/1.0", config: config),
            FizzyClient(auth: CookieAuth(sessionToken: "SECRET-SESSION"), userAgent: "wire/1.0", config: config),
            try FizzyClient(executor: Executor(), userAgent: "wire/1.0", config: config),
        ]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("big.bin")
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try big.write(to: path)

        for client in clients {
            let before = server.requests.count
            let options = RequestOptions(headers: ["X-Caller": "CALLER-SECRET"])
            _ = try await client.uploads.upload(accountId: "999", .data(UploadsUploadTests.hello), filename: "a.txt", requestOptions: options)
            _ = try await client.uploads.upload(accountId: "999", file: path, requestOptions: options)
            _ = try await client.uploads.upload(
                accountId: "999", .stream(length: Int64(big.count), open: { InputStream(data: big) }),
                filename: "s.bin", requestOptions: options)
            let seen = Array(server.requests[before...])
            #expect(seen.map(\.method) == ["POST", "PUT", "POST", "PUT", "POST", "PUT"])
            #expect(seen[0].header("Authorization") != nil || seen[0].header("Cookie") != nil)
            #expect(seen[0].header("X-Caller") == "CALLER-SECRET")
            Self.check(seen[1], length: 12)
            Self.check(seen[3], length: big.count)
            Self.check(seen[5], length: big.count)
            #expect(seen[3].body == big)
            #expect(seen[5].body == big)
        }
    }

    @Test("an empty file goes with Content-Length 0")
    func emptyOnTheWire() async throws {
        let server = try Self.server()
        defer { server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("empty.txt")
        try Data().write(to: path)
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("t"), userAgent: "wire/1.0",
            config: FizzyConfig(baseURL: server.baseURL, enableRetry: false))
        _ = try await client.uploads.upload(accountId: "999", file: path)
        let put = try #require(server.requests.last)
        Self.check(put, length: 0)
    }

    @Test("a redirect of the PUT is not followed, on its own origin either")
    func redirectNotFollowed() async throws {
        let server = try Self.server()
        defer { server.stop() }
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("t"), userAgent: "wire/1.0",
            config: FizzyConfig(baseURL: server.baseURL, enableRetry: true))
        do {
            _ = try await client.uploads.upload(accountId: "999", .data(UploadsUploadTests.hello), filename: "redirect.txt")
            Issue.record("a 307 should fail")
        } catch let error as FizzyError {
            guard case .api(_, let status, _, _, _) = error else { Issue.record("\(error)"); return }
            #expect(status == 307)
            #expect(!rendered(error).contains("SECRETSIG"))
        }
        #expect(server.count(path: "/elsewhere") == 0)
        #expect(server.requests.filter { $0.method == "PUT" }.count == 1)
    }

    @Test("progress on the SDK's own transport rises within a send, restarts at 0 on a resend, and ends at the total")
    func progressOnTheWire() async throws {
        let attempts = ProgressLog()
        let progress = ProgressLog()
        let server = try LoopbackServer { request in
            let host = request.header("Host") ?? "127.0.0.1"
            if request.method == "POST" {
                let body = directUploadAnswer(url: "http://\(host)/rails/active_storage/disk/TOKEN/big.bin")
                return .respond(status: 200, headers: [("Content-Type", "application/json")], body: Data(body.utf8))
            }
            attempts.add(1, 1)
            if attempts.values.count == 1 {
                // The first answer waits (up to 5 s) for the transport to
                // report some of this send, so the test sees a report that
                // came from URLSession, not only restart()'s 0 and finish().
                let deadline = Date().addingTimeInterval(5)
                while !progress.values.contains(where: { $0 > 0 }), Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
            return attempts.values.count == 1
                ? .respond(status: 503, headers: [("Retry-After", "0")], body: Data())
                : .respond(status: 204, headers: [], body: Data())
        }
        defer { server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("big.bin")
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try big.write(to: path)
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("t"), userAgent: "wire/1.0",
            config: FizzyConfig(baseURL: server.baseURL, enableRetry: true))
        _ = try await client.uploads.upload(accountId: "999", file: path, progress: { progress.add($0, $1) })

        let puts = server.requests.filter { $0.method == "PUT" }
        #expect(puts.count == 2)
        #expect(puts.allSatisfy { $0.body == big })
        let values = progress.values
        #expect(values.last == Int64(big.count))
        let restart = try #require(values.firstIndex(of: 0), "a resend restarts at 0: \(values)")
        let first = values[..<restart]
        let second = values[restart...]
        // The server held the first answer until the transport reported part
        // of the first send, so that report came from URLSession.
        #expect(first.contains { $0 > 0 }, "the transport reported the first send: \(values)")
        #expect(second.count > 1, "the resend reported progress: \(values)")
        #expect(zip(first, first.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(zip(second, second.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test("a send's progress arriving after the resend started is dropped")
    func lateProgressIsDropped() {
        let log = ProgressLog()
        let progress = StorageProgress({ log.add($0, $1) }, total: 10)
        progress.sent(4, attempt: 1)
        progress.restart(attempt: 2)
        progress.sent(9, attempt: 1)
        progress.sent(3, attempt: 2)
        progress.sent(20, attempt: 2)
        progress.finish()
        #expect(log.values == [4, 0, 3, 10])
    }

    @Test("a send's partial progress arriving after the upload finished is dropped")
    func progressAfterFinishIsDropped() {
        let log = ProgressLog()
        let progress = StorageProgress({ log.add($0, $1) }, total: 10)
        progress.sent(4, attempt: 1)
        progress.finish()
        progress.sent(7, attempt: 1)
        progress.finish()
        #expect(log.values == [4, 10])
    }

    @Test("a partial report of the finished attempt, after finish(), is dropped")
    func partialAfterTotalIsDropped() {
        let log = ProgressLog()
        let progress = StorageProgress({ log.add($0, $1) }, total: 10)
        progress.sent(10, attempt: 1)
        progress.finish()
        progress.sent(7, attempt: 1)
        #expect(log.values == [10])
    }

    @Test("a client or executor over URLSessionTransport(session:) builds no storage session until an upload sends")
    func storageSessionIsLazy() async throws {
        let server = try Self.server()
        defer { server.stop() }
        let transport = URLSessionTransport(session: URLSession(configuration: .ephemeral))
        let derived = try #require(transport.derivedStorage)
        let config = FizzyConfig(baseURL: server.baseURL, enableRetry: false)
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("t"), userAgent: "wire/1.0", config: config, transport: transport)
        let executor = DefaultExecutor(accessToken: "t", userAgent: "wire/1.0", config: config, transport: transport)
        _ = try FizzyClient(executor: executor, userAgent: "wire/1.0", config: config)
        _ = client.uploads
        #expect(!derived.isBuilt)
        _ = try await client.uploads.upload(accountId: "999", .data(UploadsUploadTests.hello), filename: "a.txt")
        #expect(derived.isBuilt)
    }

    @Test("a session's default headers and cookies don't reach the PUT through URLSessionTransport(session:)")
    func derivedSession() async throws {
        let server = try Self.server()
        defer { server.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["Authorization": "Bearer SESSION-DEFAULT", "X-App": "1"]
        let cookies = HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: UUID().uuidString)
        let origin = try #require(URL(string: server.baseURL))
        cookies.setCookie(try #require(HTTPCookie(properties: [
            .domain: origin.host!, .path: "/", .name: "session", .value: "COOKIE-SECRET",
        ])))
        configuration.httpCookieStorage = cookies
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("t"), userAgent: "wire/1.0",
            config: FizzyConfig(baseURL: server.baseURL, enableRetry: false),
            transport: URLSessionTransport(session: session))
        _ = try await client.uploads.upload(accountId: "999", .data(UploadsUploadTests.hello), filename: "a.txt")
        let create = try #require(server.requests.first { $0.method == "POST" })
        // The setup would leak: the API request carries both.
        #expect(create.header("X-App") == "1")
        #expect(create.header("Cookie")?.contains("COOKIE-SECRET") == true)
        let put = try #require(server.requests.last)
        Self.check(put, length: 12)
        #expect(put.header("X-App") == nil)
    }
}

/// A source stream that hands out `failAfter` bytes of `data`, then fails a
/// read, as a file on a failing disk can.
final class FailingInputStream: InputStream, @unchecked Sendable {
    private let data: Data
    private let failAfter: Int
    private var offset = 0
    private var status: Stream.Status = .notOpen

    init(_ data: Data, failAfter: Int) {
        self.data = data
        self.failAfter = failAfter
        super.init(data: Data())
    }

    override func open() { status = .open }
    override func close() { status = .closed }
    override var streamStatus: Stream.Status { status }
    override var streamError: (any Error)? { status == .error ? URLError(.cannotOpenFile) : nil }
    override var hasBytesAvailable: Bool { status == .open }

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        guard offset < failAfter else {
            status = .error
            return -1
        }
        let count = min(len, failAfter - offset)
        data.copyBytes(to: buffer, from: offset..<(offset + count))
        offset += count
        return count
    }
}
