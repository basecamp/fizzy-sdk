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
@testable import FizzyUploads

// The storage hop is bounded wherever no bytes move, never as a whole (README
// "Uploads"). These run the SDK's own storage transport (StorageTransport,
// the one every client builds by default) against raw sockets on 127.0.0.1
// that misbehave on purpose, with the stall bound shortened through the
// client's private override.

/// A TCP listener on 127.0.0.1 over POSIX sockets whose every connection is
/// handed to `handler` on its own thread, so a test can take a request and
/// never answer, read it slowly, or answer only part of it.
final class RawServer: @unchecked Sendable {
    typealias Handler = @Sendable (_ connection: Int32, _ index: Int, _ server: RawServer) -> Void

    private let fd: Int32
    let port: UInt16
    private let handler: Handler
    private let lock = NSLock()
    // Guarded by `lock`.
    private var open: [Int32] = []
    private var heads: [String] = []
    private var accepted = 0
    private var stopped = false
    private let finished = DispatchSemaphore(value: 0)

    var origin: String { "http://127.0.0.1:\(port)" }
    var requests: [String] { lock.withLock { heads } }
    var connections: Int { lock.withLock { accepted } }
    var isStopped: Bool { lock.withLock { stopped } }

    /// `receiveBuffer` sets SO_RCVBUF on the listener, which accepted
    /// connections inherit: a small one makes a slow reader slow the sender.
    init(receiveBuffer: Int32? = nil, handler: @escaping Handler) throws {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw POSIXError(.EIO) }
        if var size = receiveBuffer {
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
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
        self.port = UInt16(bigEndian: address.sin_port)
        self.handler = handler
        Thread { [self] in acceptLoop() }.start()
    }

    /// Stops accepting, and shuts every connection down so a handler blocked
    /// on one returns.
    func stop() {
        let connections = lock.withLock {
            stopped = true
            return open
        }
        for connection in connections { shutdown(connection, Int32(SHUT_RDWR)) }
        finished.wait()
    }

    func record(_ head: String) { lock.withLock { heads.append(head) } }

    private func acceptLoop() {
        while !isStopped {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 20) > 0 else { continue }
            let connection = accept(fd, nil, nil)
            guard connection >= 0 else { continue }
            #if canImport(Darwin)
            var on: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let index = lock.withLock { () -> Int in
                open.append(connection)
                accepted += 1
                return accepted - 1
            }
            Thread { [self] in
                handler(connection, index, self)
                lock.withLock { open.removeAll { $0 == connection } }
                close(connection)
            }.start()
        }
        close(fd)
        finished.signal()
    }

    // MARK: Connection helpers

    /// Reads a request head (to the blank line); nil when the peer goes.
    /// What came after the head is in `rest`.
    static func readHead(_ connection: Int32) -> (head: String, rest: Data)? {
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                return (String(decoding: received[..<end.lowerBound], as: UTF8.self), Data(received[end.upperBound...]))
            }
            let count = recv(connection, &buffer, buffer.count, 0)
            guard count > 0 else { return nil }
            received.append(contentsOf: buffer[0..<count])
        }
    }

    static func contentLength(_ head: String) -> Int {
        head.split(separator: "\r\n").compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
            return Int(parts[1].trimmingCharacters(in: .whitespaces))
        }.first ?? 0
    }

    /// Reads the rest of a body of `length`, `chunk` bytes a read with
    /// `pause` between reads; the bytes read (fewer when the peer goes).
    @discardableResult
    static func readBody(_ connection: Int32, length: Int, already: Int, chunk: Int = 65536, pause: TimeInterval = 0) -> Int {
        var got = already
        var buffer = [UInt8](repeating: 0, count: chunk)
        while got < length {
            let count = recv(connection, &buffer, min(chunk, length - got), 0)
            guard count > 0 else { break }
            got += count
            if pause > 0 { Thread.sleep(forTimeInterval: pause) }
        }
        return got
    }

    static func send(_ connection: Int32, _ text: String) {
        let data = Array(text.utf8)
        var offset = 0
        while offset < data.count {
            // Linux has no SO_NOSIGPIPE: a write to a peer that has gone
            // asks not to raise SIGPIPE instead.
            #if canImport(Darwin)
            let count = data[offset...].withUnsafeBytes { Darwin.send(connection, $0.baseAddress, $0.count, 0) }
            #else
            let count = data[offset...].withUnsafeBytes { Glibc.send(connection, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            #endif
            guard count > 0 else { return }
            offset += count
        }
    }

    /// Takes a whole request and records its head.
    static func take(_ connection: Int32, _ server: RawServer, chunk: Int = 65536, pause: TimeInterval = 0) -> Bool {
        guard let (head, rest) = readHead(connection) else { return false }
        server.record(head)
        let length = contentLength(head)
        return readBody(connection, length: length, already: rest.count, chunk: chunk, pause: pause) >= length
    }

    /// Holds the connection open, answering nothing, until the server stops.
    static func hold(_ server: RawServer) {
        while !server.isStopped { Thread.sleep(forTimeInterval: 0.02) }
    }
}

/// Answers the create with a direct upload to `storageURL`; the PUT rides
/// `storage`, else the SDK's own storage transport, as any client's would.
struct CreateAnswer: Transport {
    let storageURL: String
    var storage: (any Transport)?

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let body = directUploadAnswer(url: storageURL)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        return (Data(body.utf8), response)
    }

    var storageTransport: any Transport { storage ?? StorageTransport.shared }
}

@Suite("Uploads: the storage hop's bounds", .serialized)
struct StorageStallTests {
    static let secretPath = "/rails/active_storage/disk/SECRETTOKEN/a.bin?sig=SECRETSIG"

    /// A client whose PUT goes to `storageURL` on the default storage
    /// transport (or `storage`), with the stall bound at `stall`. Its API
    /// timeout is short on purpose: the PUT must not inherit it.
    static func client(
        _ storageURL: String, stall: TimeInterval?, retry: Bool = false, apiTimeout: TimeInterval = 1,
        storage: (any Transport)? = nil
    ) -> FizzyClient {
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("t"), userAgent: "stall/1.0",
            config: FizzyConfig(enableRetry: retry, timeoutInterval: apiTimeout),
            transport: CreateAnswer(storageURL: storageURL, storage: storage))
        if let stall { client.httpClient.overrideStorageStall(stall) }
        return client
    }

    static func bytes(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 13) })
    }

    /// The upload's error, checked: a retryable .network, never a
    /// cancellation, naming `phase` and no more of the URL than its origin.
    static func expectTimeout(_ error: any Error, naming phase: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!(error is CancellationError), "a stall is not a cancellation", sourceLocation: sourceLocation)
        guard let fizzy = error as? FizzyError, case .network(let message, let cause) = fizzy else {
            Issue.record("expected FizzyError.network, got \(error)", sourceLocation: sourceLocation)
            return
        }
        #expect(fizzy.isRetryable, sourceLocation: sourceLocation)
        #expect(message.contains(phase), "\(message)", sourceLocation: sourceLocation)
        #expect((cause as? URLError)?.code == .timedOut, "\(String(describing: cause))", sourceLocation: sourceLocation)
        let rendered = "\(fizzy) \(message) \(String(describing: cause)) \(fizzy.localizedDescription)"
        #expect(!rendered.contains("SECRET"), "\(rendered)", sourceLocation: sourceLocation)
    }

    @Test("a storage host that takes the PUT and never answers fails within the stall bound, naming the wait")
    func neverAnswers() async throws {
        let server = try RawServer { connection, _, server in
            _ = RawServer.take(connection, server)
            RawServer.hold(server)
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 0.5)
        let start = Date()
        do {
            _ = try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin")
            Issue.record("a PUT nobody answers should fail")
        } catch {
            Self.expectTimeout(error, naming: "stalled: no bytes moved for 500 ms while waiting for the storage service to answer")
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed >= 0.45 && elapsed < 5, "\(elapsed)")
        #expect(server.requests.count == 1)
        #expect(server.requests.first?.hasPrefix("PUT ") == true)
    }

    @Test("a stalled PUT is resent like any network failure, and the resend succeeds")
    func stallIsResent() async throws {
        let server = try RawServer { connection, index, server in
            guard RawServer.take(connection, server) else { return }
            if index == 0 {
                RawServer.hold(server)
            } else {
                RawServer.send(connection, "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            }
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 0.5, retry: true)
        _ = try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin")
        #expect(server.requests.count == 2)
        #expect(server.requests.allSatisfy { $0.hasPrefix("PUT ") })
    }

    @Test("a storage host that never reads the body fails within the stall bound while sending")
    func neverReads() async throws {
        let server = try RawServer(receiveBuffer: 16 * 1024) { connection, _, server in
            if let (head, _) = RawServer.readHead(connection) { server.record(head) }
            RawServer.hold(server)
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 0.5)
        let big = Self.bytes(16 << 20)
        // On corelibs an in-memory body is timed from the handover, as a
        // whole: only a streamed one is timed by its sends there.
        let source: UploadsService.UploadSource = StorageTransport.platformDelegatesAnswer
            ? .data(big) : .stream(length: Int64(big.count), open: { InputStream(data: big) })
        let start = Date()
        do {
            _ = try await client.uploads.upload(accountId: "1", source, filename: "a.bin")
            Issue.record("a PUT whose body is never taken should fail")
        } catch {
            Self.expectTimeout(error, naming: "while sending the file")
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test("a slow but progressing transfer longer than the stall bound succeeds, whatever the API timeout")
    func slowTransferSucceeds() async throws {
        // On corelibs an in-memory body is bounded from the handover as a
        // whole (README "Uploads"): there the slow transfer is streamed.
        try await Self.slowTransfer(storage: nil, streamed: !StorageTransport.platformDelegatesAnswer)
    }

    /// An upload over `storage` (the SDK's own by default) that a server
    /// reads slowly for over three stall bounds, then answers.
    /// `streamed`: the bytes go as a `.stream` source rather than `.data`.
    static func slowTransfer(
        storage: (any Transport)?, streamed: Bool = false, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        // URLSession reports an in-memory body's sends in steps of a MiB or
        // two, so the gap the watchdog sees is such a step at the server's
        // read rate. The server reads up to 128 KiB a read with a 10 ms pause
        // after each: a step every ~0.2 s, a tenth of the 2 s bound, leaving
        // room for a loaded host (a 1 s bound and ~0.5 s steps stalled on CI). Those pauses alone (a sleep never ends early) hold the
        // slow part over three bounds. The tail is then read at once, so what
        // the kernel holds after the last byte is taken (which reads as the
        // wait for the answer) drains well inside the bound.
        let stall: TimeInterval = 2
        let chunk = 128 * 1024
        let pause: TimeInterval = 0.01
        let slowBytes = (Int(3 * stall / pause) + 25) * chunk
        let size = slowBytes + (8 << 20)
        let server = try RawServer(receiveBuffer: 512 * 1024) { connection, _, server in
            guard let (head, rest) = RawServer.readHead(connection) else { return }
            server.record(head)
            let slow = RawServer.readBody(connection, length: slowBytes, already: rest.count, chunk: chunk, pause: pause)
            guard RawServer.readBody(connection, length: size, already: slow) >= size else { return }
            RawServer.send(connection, "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        defer { server.stop() }
        // An API timeout of 1 s, and a transfer of over three stall bounds:
        // it goes through only when neither bounds the hop as a whole.
        let client = Self.client(server.origin + Self.secretPath, stall: stall, apiTimeout: 1, storage: storage)
        let block = Self.bytes(1 << 20)
        var data = Data(capacity: size)
        while data.count < size { data.append(block.prefix(size - data.count)) }
        let start = Date()
        let source: UploadsService.UploadSource = streamed
            ? .stream(length: Int64(size), open: { [data] in InputStream(data: data) })
            : .data(data)
        _ = try await client.uploads.upload(accountId: "1", source, filename: "a.bin")
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed > 3 * stall, "the transfer outlasted three stall bounds: \(elapsed)", sourceLocation: sourceLocation)
        #expect(server.requests.count == 1, sourceLocation: sourceLocation)
    }

    @Test("the wait for the answer is the stall bound, not the API timeout")
    func answerWaitIsNotTheAPITimeout() async throws {
        let server = try RawServer { connection, _, server in
            guard RawServer.take(connection, server) else { return }
            Thread.sleep(forTimeInterval: 2.5)
            RawServer.send(connection, "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        defer { server.stop() }
        // API timeout 1 s; the stall bound its default two minutes.
        let client = Self.client(server.origin + Self.secretPath, stall: nil, apiTimeout: 1)
        _ = try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin")
        #expect(server.requests.count == 1)
    }

    @Test("time spent reading the caller's source is not counted")
    func slowSourceIsNotAStall() async throws {
        let size = 64 * 1024
        let server = try RawServer { connection, _, server in
            guard RawServer.take(connection, server) else { return }
            RawServer.send(connection, "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 0.5)
        let data = Self.bytes(size)
        let stalls = Locked(0)
        _ = try await client.uploads.upload(
            accountId: "1",
            .stream(length: Int64(size), open: { SlowInputStream(data, stallAfter: 1000, for: 1.5, counting: stalls) }),
            filename: "a.bin")
        // Each stream the SDK opens blocks once: the hash's, then the PUT's
        // (a stream opened only to check it is fresh is never read).
        #expect(stalls.get() == 2)
        #expect(server.requests.count == 1)
    }

    @Test("time spent opening the caller's source is not counted")
    func slowOpenIsNotAStall() async throws {
        let size = 64 * 1024
        let server = try RawServer { connection, _, server in
            guard RawServer.take(connection, server) else { return }
            RawServer.send(connection, "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 0.4)
        let data = Self.bytes(size)
        let opens = Locked(0)
        // A file on a network mount: every open() takes over twice the bound.
        _ = try await client.uploads.upload(
            accountId: "1",
            .stream(length: Int64(size), open: { SlowInputStream(data, opening: 1, counting: opens) }),
            filename: "a.bin")
        // The hash's and the PUT's, the second on the watchdog's clock had
        // it not been stopped.
        #expect(opens.get() == 2)
        #expect(server.requests.count == 1)
    }

    // corelibs' session can't hear the answer apart from the task's end
    // (StorageTransport.delegatesAnswer): there a stalled answer body is a
    // stall, a departure README "Uploads" names.
    #if !canImport(FoundationNetworking)
    @Test("a stall in the answer's body, once its status has come, leaves the status standing")
    func answerBodyStallKeepsTheStatus() async throws {
        let server = try RawServer { connection, _, server in
            guard RawServer.take(connection, server) else { return }
            // A Content-Type, or URLSession holds the answer back to sniff
            // its body's type.
            RawServer.send(connection, "HTTP/1.1 201 Created\r\nContent-Type: application/xml\r\nContent-Length: 100\r\n\r\npartial")
            RawServer.hold(server)
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 0.5, apiTimeout: 3)
        let start = Date()
        _ = try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin")
        #expect(Date().timeIntervalSince(start) < 2.5)
    }
    #endif

    // MARK: The SDK's own session timed by its body reads, as on corelibs

    /// The SDK's storage session as Linux drives it: its task delegate
    /// doesn't hear the answer, so the upload races the send and times it by
    /// the body's reads. Built on Apple platforms too, so the path runs here.
    static func readTimedStorage() -> StorageTransport {
        StorageTransport(
            session: URLSession(configuration: storageConfiguration(from: .ephemeral)), owned: true,
            delegatesAnswer: false)
    }

    @Test("read-timed: a slow but progressing streamed upload longer than the stall bound succeeds")
    func readTimedSlowTransferSucceeds() async throws {
        try await Self.slowTransfer(storage: Self.readTimedStorage(), streamed: true)
    }

    @Test("read-timed: a slow but progressing in-memory upload longer than the stall bound succeeds")
    func idleTimedSlowTransferSucceeds() async throws {
        // No watchdog times it: URLSession's idle timer, re-armed by the
        // send, is the bound, never a cap from the handover.
        try await Self.slowTransfer(storage: Self.readTimedStorage(), streamed: false)
    }

    @Test("read-timed: an in-memory upload nobody answers fails on URLSession's idle timer at the stall bound")
    func readTimedNeverAnswers() async throws {
        let server = try RawServer { connection, _, server in
            _ = RawServer.take(connection, server)
            RawServer.hold(server)
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 0.5, storage: Self.readTimedStorage())
        let start = Date()
        do {
            _ = try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin")
            Issue.record("a PUT nobody answers should fail")
        } catch {
            Self.expectTimeout(error, naming: "while waiting for the storage service to answer")
        }
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(server.requests.count == 1)
    }

    @Test("read-timed: a storage host that never reads a streamed body fails while sending")
    func readTimedNeverReads() async throws {
        let server = try RawServer(receiveBuffer: 16 * 1024) { connection, _, server in
            if let (head, _) = RawServer.readHead(connection) { server.record(head) }
            RawServer.hold(server)
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 0.5, storage: Self.readTimedStorage())
        let start = Date()
        do {
            let bytes = Self.bytes(16 << 20)
            _ = try await client.uploads.upload(
                accountId: "1", .stream(length: Int64(bytes.count), open: { InputStream(data: bytes) }), filename: "a.bin")
            Issue.record("a PUT whose body is never taken should fail")
        } catch {
            Self.expectTimeout(error, naming: "while sending the file")
        }
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(server.requests.count == 1, "the PUT reached the storage host")
    }

    @Test("read-timed: the caller's cancellation is a cancellation, not a stall")
    func readTimedCallerCancellation() async throws {
        let server = try RawServer { connection, _, server in
            _ = RawServer.take(connection, server)
            RawServer.hold(server)
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 5, storage: Self.readTimedStorage())
        let task = Task { try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin") }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("a cancelled upload should throw")
        } catch {
            #expect(error is CancellationError, "\(error)")
        }
    }

    #if os(macOS)
    @Test("a proxy that never answers CONNECT for an https storage host fails within the bound, connecting")
    func blackHoleProxy() async throws {
        let proxy = try RawServer { connection, _, server in
            if let (head, _) = RawServer.readHead(connection) { server.record(head) }
            RawServer.hold(server)
        }
        defer { proxy.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        // kCFNetworkProxiesHTTPS{Enable,Proxy,Port}: an explicit proxy, which
        // no loopback bypass skips.
        configuration.connectionProxyDictionary = [
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(proxy.port),
        ]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let storage = URLSessionTransport(session: session).storageTransport
        #expect(storage is StorageTransport)
        let client = Self.client("https://storage.example.test" + Self.secretPath, stall: 0.5, storage: storage)
        let start = Date()
        do {
            _ = try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin")
            Issue.record("a black-hole proxy should fail the PUT")
        } catch {
            Self.expectTimeout(error, naming: "while connecting to the storage service")
        }
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(proxy.requests.first?.hasPrefix("CONNECT storage.example.test:443") == true, "\(proxy.requests)")
    }
    #endif

    @Test("a storage transport of the app's own that never answers is abandoned at the stall bound")
    func customTransportNeverAnswers() async throws {
        let hung = HungTransport()
        let client = Self.client("https://storage.example.test" + Self.secretPath, stall: 0.5, storage: hung)
        let start = Date()
        do {
            _ = try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin")
            Issue.record("a storage transport that never answers should fail the PUT")
        } catch {
            Self.expectTimeout(error, naming: "while waiting for the storage service to answer")
        }
        #expect(Date().timeIntervalSince(start) < 5)
        // Its call was cancelled, not left running.
        let deadline = Date().addingTimeInterval(2)
        while !hung.cancelled, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(hung.cancelled)
    }

    @Test("a caller's cancellation that lands as the watchdog lapses is a cancellation, not a stall")
    func callerCancellationAfterLapse() async throws {
        // The watchdog lapses and cancels the transport's call; the caller
        // cancels the upload in that moment, before the upload reads the
        // lapse it was handed.
        let upload = Locked<Task<UploadedFile, any Error>?>(nil)
        let hung = HungTransport(onCancel: { upload.get()?.cancel() })
        let client = Self.client("https://storage.example.test" + Self.secretPath, stall: 0.3, storage: hung)
        let task = Task { try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin") }
        upload.set(task)
        do {
            _ = try await task.value
            Issue.record("a cancelled upload should throw")
        } catch {
            #expect(error is CancellationError, "\(error)")
        }
    }

    @Test("the caller's cancellation is a cancellation, not a stall")
    func callerCancellation() async throws {
        let server = try RawServer { connection, _, server in
            _ = RawServer.take(connection, server)
            RawServer.hold(server)
        }
        defer { server.stop() }
        let client = Self.client(server.origin + Self.secretPath, stall: 5)
        let task = Task { try await client.uploads.upload(accountId: "1", .data(Self.bytes(12)), filename: "a.bin") }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("a cancelled upload should throw")
        } catch {
            #expect(error is CancellationError, "\(error)")
        }
    }

    @Test("the watchdog pauses for the source, re-arms on progress, and moves only forward")
    func watchdogUnit() async throws {
        let fired = Locked<StorageWatchdog.Phase?>(nil)
        let watchdog = StorageWatchdog(limit: 0.3, connectLimit: nil, expected: 10, observesSends: true, phase: .connecting)
        watchdog.start { fired.set($0) }
        watchdog.pause()
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(fired.get() == nil, "paused for the source")
        watchdog.resume(yielded: true)
        watchdog.sent(4)
        #expect(watchdog.current == .sending)
        watchdog.sent(10)
        #expect(watchdog.current == .awaiting)
        watchdog.sent(4)
        #expect(watchdog.current == .awaiting, "phases only advance")
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(fired.get() == .awaiting)
    }

    @Test("a lapse while connecting names the connect bound, not the stall bound")
    func connectLapseNamesTheConnectBound() async throws {
        let watchdog = StorageWatchdog(limit: 5, connectLimit: 0.3, expected: 10, observesSends: false, phase: .connecting)
        defer { watchdog.stop() }
        #expect(watchdog.limit(in: .sending) == 5)
        do {
            _ = try await sendWatched(watchdog: watchdog) {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                throw CancellationError()
            }
            Issue.record("a send that never answers should lapse")
        } catch let stall as StorageStall {
            #expect(stall.phase == .connecting)
            #expect(stall.after == 0.3)
        }
    }

    @Test("a stream of source reads moves one timer, which is gone once the watchdog stops")
    func watchdogOneTimer() async throws {
        let fired = Locked<StorageWatchdog.Phase?>(nil)
        let watchdog = StorageWatchdog(limit: 0.3, connectLimit: nil, expected: 1 << 30, observesSends: true, phase: .sending)
        watchdog.start { fired.set($0) }
        // As a 64 KiB-chunked stream at speed reads its source.
        for _ in 0..<20_000 {
            watchdog.pause()
            watchdog.resume(yielded: true)
        }
        #expect(watchdog.timersMade == 1, "one timer per attempt, moved rather than added to")
        // The last read re-armed it: it still lapses, once, a bound later.
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(fired.get() == .sending)
        #expect(!watchdog.hasTimer, "a lapse ends the timer")

        let stopped = StorageWatchdog(limit: 60, connectLimit: nil, expected: 10, observesSends: true, phase: .sending)
        stopped.start { _ in }
        for _ in 0..<1_000 { stopped.resume(yielded: true); stopped.pause() }
        stopped.stop()
        #expect(stopped.timersMade == 1)
        #expect(!stopped.hasTimer, "the upload's end cancels its timer")
    }

    @Test("an answer that has arrived wins over a lapse the watchdog read before it")
    func answerWinsOverStaleLapse() async throws {
        let watchdog = StorageWatchdog(limit: 60, connectLimit: nil, expected: 0, observesSends: true, phase: .awaiting)
        let delegate = WatchedStorageDelegate(watchdog: watchdog, onSent: nil, reopen: nil)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "http://127.0.0.1:9/"))
        let task = session.dataTask(with: url)
        let created = try #require(HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil))
        // The deadline lapsed in .awaiting and read that phase; the 201 is
        // stored before its handler decides: the answer stands.
        let (_, response) = try await withCheckedThrowingContinuation { continuation in
            #expect(delegate.begin(task, continuation))
            delegate.urlSession(session, dataTask: task, didReceive: created) { _ in }
            delegate.lapsed(in: .awaiting)
        }
        #expect((response as? HTTPURLResponse)?.statusCode == 201)
    }

    @Test("a lapse before any answer is a stall naming its phase")
    func lapseWithoutAnswerStalls() async throws {
        let watchdog = StorageWatchdog(limit: 60, connectLimit: nil, expected: 0, observesSends: true, phase: .awaiting)
        let delegate = WatchedStorageDelegate(watchdog: watchdog, onSent: nil, reopen: nil)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: try #require(URL(string: "http://127.0.0.1:9/")))
        do {
            _ = try await withCheckedThrowingContinuation { continuation in
                #expect(delegate.begin(task, continuation))
                delegate.lapsed(in: .awaiting)
            }
            Issue.record("a lapse before the answer should stall")
        } catch let stall as StorageStall {
            #expect(stall.phase == .awaiting)
        }
    }

    @Test("making a fresh body stream for a resend stops the clock, which runs again after")
    func reopenIsNotAStall() async throws {
        let fired = Locked<StorageWatchdog.Phase?>(nil)
        let watchdog = StorageWatchdog(limit: 0.3, connectLimit: nil, expected: 10, observesSends: true, phase: .sending)
        let delegate = WatchedStorageDelegate(watchdog: watchdog, onSent: nil, reopen: {
            // A stat and an open on a network mount, over twice the bound.
            Thread.sleep(forTimeInterval: 0.7)
            return InputStream(data: Data())
        })
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: try #require(URL(string: "http://127.0.0.1:9/")))
        watchdog.start { fired.set($0) }
        let handed = Locked(false)
        delegate.urlSession(session, task: task, needNewBodyStream: { stream in handed.set(stream != nil) })
        #expect(handed.get())
        #expect(fired.get() == nil, "the reopen was the source's time")
        // Paused, not disabled: it still lapses a bound later.
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(fired.get() == .sending)
    }

    @Test("a PUT cancelled before it begins cancels its task rather than leave it suspended")
    func cancelledBeforeBeginCancelsTask() async throws {
        let watchdog = StorageWatchdog(limit: 60, connectLimit: nil, expected: 0, observesSends: true, phase: .connecting)
        let delegate = WatchedStorageDelegate(watchdog: watchdog, onSent: nil, reopen: nil)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: try #require(URL(string: "http://127.0.0.1:9/")))
        delegate.cancel()
        do {
            _ = try await withCheckedThrowingContinuation { continuation in
                #expect(!delegate.begin(task, continuation))
            }
            Issue.record("a cancelled PUT should throw")
        } catch {
            #expect((error as? URLError)?.code == .cancelled, "\(error)")
        }
        #expect(task.state != .suspended)
    }
}

/// A tiny lock box for test state.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ new: Value) { lock.withLock { value = new } }
}

/// A storage transport that takes the PUT and never answers, noting when its
/// call is cancelled.
final class HungTransport: Transport, @unchecked Sendable {
    private let state = Locked(false)
    var cancelled: Bool { state.get() }
    /// Called as its call is cancelled, before that call returns.
    private let onCancel: (@Sendable () -> Void)?

    init(onCancel: (@Sendable () -> Void)? = nil) {
        self.onCancel = onCancel
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            try await withTaskCancellationHandler {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            } onCancel: { [onCancel] in
                onCancel?()
            }
        } catch {
            state.set(true)
            throw error
        }
        throw URLError(.timedOut)
    }

    var storageTransport: any Transport { self }
}

/// A source that blocks once, for `seconds`, after `stallAfter` bytes (a
/// slow disk or pipe), or on every open: time the stall bound must not count.
final class SlowInputStream: InputStream, @unchecked Sendable {
    private let data: Data
    private let stallAfter: Int
    private let seconds: TimeInterval
    private let stalls: Locked<Int>?
    private let opening: TimeInterval
    private let opens: Locked<Int>?
    private var offset = 0
    private var stalled = false
    private var status: Stream.Status = .notOpen

    init(_ data: Data, stallAfter: Int, for seconds: TimeInterval, counting stalls: Locked<Int>? = nil) {
        self.data = data
        self.stallAfter = stallAfter
        self.seconds = seconds
        self.stalls = stalls
        self.opening = 0
        self.opens = nil
        super.init(data: Data())
    }

    /// A source whose every `open()` blocks for `seconds`, then reads at
    /// once: a file on a slow network mount.
    init(_ data: Data, opening seconds: TimeInterval, counting opens: Locked<Int>) {
        self.data = data
        self.stallAfter = data.count
        self.seconds = 0
        self.stalls = nil
        self.opening = seconds
        self.opens = opens
        super.init(data: Data())
    }

    override func open() {
        opens.map { $0.set($0.get() + 1) }
        if opening > 0 { Thread.sleep(forTimeInterval: opening) }
        status = .open
    }
    override func close() { status = .closed }
    override var streamStatus: Stream.Status { status }
    override var hasBytesAvailable: Bool { status == .open && offset < data.count }

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        if !stalled, offset >= stallAfter {
            stalled = true
            stalls.map { $0.set($0.get() + 1) }
            Thread.sleep(forTimeInterval: seconds)
        }
        // A read never crosses stallAfter, so the stall falls between reads.
        let count = min(len, data.count - offset, offset < stallAfter ? stallAfter - offset : len)
        guard count > 0 else { return 0 }
        data.copyBytes(to: buffer, from: offset..<(offset + count))
        offset += count
        return count
    }
}
