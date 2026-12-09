import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The storage hop's watchdog (README "Uploads"): every phase of an upload's
// PUT in which no bytes move is bounded, the hop as a whole is not. It lives
// with the upload rather than in core, so an app that never uploads links
// none of it. It drives the SDK's own storage session (`StorageTransport`,
// in core) through a delegate of its own, and races an app's transport.

/// Why a storage PUT attempt was given up: no bytes moved for `after` while
/// it was in `phase`. It names no URL.
struct StorageStall: Error, Sendable {
    let phase: StorageWatchdog.Phase
    let after: TimeInterval
}

/// Fails one storage PUT attempt when no bytes move for its limit, in any
/// phase: it calls its handler, once, with the phase it lapsed in. Progress
/// re-arms it. Time spent reading the caller's source is not counted
/// (`pause()`/`resume(yielded:)`), so a slow source is never taken for a
/// stalled network. It runs from before the connection is made until the
/// answer's body has been read, and bounds no phase as a whole.
final class StorageWatchdog: @unchecked Sendable {
    /// How far an attempt has got. Phases only advance.
    enum Phase: Int, Comparable, Sendable, CustomStringConvertible {
        case connecting, sending, awaiting, receiving

        static func < (lhs: Phase, rhs: Phase) -> Bool { lhs.rawValue < rhs.rawValue }

        var description: String {
            switch self {
            case .connecting: "connecting to the storage service"
            case .sending: "sending the file"
            case .awaiting: "waiting for the storage service to answer"
            case .receiving: "reading the storage service's answer"
            }
        }
    }

    let limit: TimeInterval
    /// The tighter bound while connecting, if any.
    private let connectLimit: TimeInterval?
    /// The body's length: a send reported at it is the whole body sent.
    private let expected: Int64
    /// Whether URLSession reports this attempt's sends (`sent(_:)`); else a
    /// body read to its end is the body handed over (`bodyEnded()`).
    private let observesSends: Bool

    private let lock = NSLock()
    // Guarded by `lock`.
    private var phase: Phase
    private var last: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var pausedAt: UInt64?
    private var generation = 0
    private var armed = false
    private var stopped = false
    private var callerCancelled = false
    private var handler: (@Sendable (Phase) -> Void)?

    init(
        limit: TimeInterval, connectLimit: TimeInterval?, expected: Int64, observesSends: Bool, phase: Phase
    ) {
        self.limit = limit
        self.connectLimit = connectLimit
        self.expected = expected
        self.observesSends = observesSends
        self.phase = phase
    }

    /// Arms the watchdog: `onStall` runs once, off any lock, if it lapses.
    func start(onStall: @escaping @Sendable (Phase) -> Void) {
        lock.withLock {
            guard !armed, !stopped else { return }
            armed = true
            handler = onStall
            last = DispatchTime.now().uptimeNanoseconds
            schedule(after: currentLimit)
        }
    }

    /// Ends the watchdog; it never fires after this.
    func stop() {
        lock.withLock {
            stopped = true
            generation &+= 1
            handler = nil
        }
    }

    /// The caller cancelled: their cancellation stands, not a stall.
    func cancelledByCaller() {
        lock.withLock { callerCancelled = true }
    }

    /// The phase the attempt is in.
    var current: Phase { lock.withLock { phase } }

    /// Bytes moved.
    func progress() {
        lock.withLock { last = DispatchTime.now().uptimeNanoseconds }
    }

    /// URLSession reports `total` body bytes sent.
    func sent(_ total: Int64) {
        lock.withLock {
            last = DispatchTime.now().uptimeNanoseconds
            advance(to: total >= expected ? .awaiting : .sending)
        }
    }

    /// The body was read to its end by a transport that reports no sends: the
    /// SDK has handed over every byte, and waits for the answer.
    func bodyEnded() {
        guard !observesSends else { return }
        lock.withLock { advance(to: .awaiting) }
    }

    /// The answer's status and headers arrived.
    func answered() {
        lock.withLock { advance(to: .receiving) }
    }

    /// Stops the clock while the caller's source is read. Once the answer
    /// has arrived the body no longer holds the attempt up, so a read then
    /// pauses nothing.
    func pause() {
        lock.withLock {
            if phase < .receiving { pausedAt = DispatchTime.now().uptimeNanoseconds }
        }
    }

    /// Restarts the clock after a source read: from now when it yielded
    /// bytes (the transport has just taken them), else from where it stood,
    /// less the time spent in the source.
    func resume(yielded: Bool) {
        lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            guard let paused = pausedAt else {
                if yielded { last = now }
                return
            }
            last = yielded ? now : last &+ (now &- paused)
            pausedAt = nil
            if armed, !stopped { schedule(after: remaining(now: now)) }
        }
    }

    // MARK: Called with `lock` held

    private var currentLimit: TimeInterval {
        if phase == .connecting, let connectLimit { return min(limit, connectLimit) }
        return limit
    }

    private func remaining(now: UInt64) -> TimeInterval {
        let elapsed = TimeInterval(now &- min(last, now)) / 1_000_000_000
        return currentLimit - elapsed
    }

    private func advance(to next: Phase) {
        guard next > phase else { return }
        phase = next
        last = DispatchTime.now().uptimeNanoseconds
        // A source read still under way (URLSession sending on after an
        // early answer) no longer holds the clock: the answer is in.
        if next >= .receiving, pausedAt != nil {
            pausedAt = nil
            if armed, !stopped { schedule(after: currentLimit) }
        }
    }

    private func schedule(after seconds: TimeInterval) {
        generation &+= 1
        let scheduled = generation
        DispatchQueue.global().asyncAfter(deadline: .now() + max(seconds, 0)) { [weak self] in
            self?.check(scheduled)
        }
    }

    // MARK: -

    /// A scheduled check: fires when the limit has lapsed since the last
    /// progress, else checks again when it would. A stall is recorded only
    /// while the caller has not cancelled: once they have, theirs stands.
    private func check(_ scheduled: Int) {
        let fire: (@Sendable (Phase) -> Void, Phase)? = lock.withLock {
            guard scheduled == generation, armed, !stopped, pausedAt == nil, !callerCancelled else { return nil }
            let left = remaining(now: DispatchTime.now().uptimeNanoseconds)
            if left > 0 {
                schedule(after: left)
                return nil
            }
            stopped = true
            let fire = handler.map { ($0, phase) }
            handler = nil
            return fire
        }
        if let (handler, phase) = fire { handler(phase) }
    }
}

/// Sends `request` over a transport of the app's own (`FizzyClient`'s
/// `storageTransport`), bounded by `watchdog`: its `data(for:)` is raced
/// against it, and abandoned, cancelled, when it lapses, which throws
/// `StorageStall`. Such a transport reports no sends, so what moves the
/// clock is what the SDK can see: its reads of a streamed body, which the
/// `ExactLengthInputStream` reports, and the answer. A body handed over in
/// memory (`httpBody`) is all handed over at once, so its wait for the
/// answer starts there. A caller's cancellation cancels the call and throws
/// `CancellationError` at once.
func sendWatched(
    _ request: URLRequest, over transport: any Transport, watchdog: StorageWatchdog
) async throws -> (Data, URLResponse) {
    let race = StorageRace()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            guard race.begin(continuation) else { return }
            let work = Task {
                do {
                    race.finish(.success(try await transport.data(for: request)))
                } catch {
                    race.finish(.failure(error))
                }
            }
            race.hold(work)
            watchdog.start { phase in
                race.finish(.failure(StorageStall(phase: phase, after: watchdog.limit)))
                work.cancel()
            }
        }
    } onCancel: {
        watchdog.cancelledByCaller()
        race.finish(.failure(CancellationError()))
        race.cancel()
    }
}

/// One answer for a raced call, whichever comes first: the transport's, the
/// watchdog's stall, or the caller's cancellation.
private final class StorageRace: @unchecked Sendable {
    private let lock = NSLock()
    // Guarded by `lock`.
    private var continuation: CheckedContinuation<(Data, URLResponse), any Error>?
    private var work: Task<Void, Never>?
    private var done = false

    /// False when the race was already decided (cancelled before it began),
    /// in which case the continuation has been resumed.
    func begin(_ continuation: CheckedContinuation<(Data, URLResponse), any Error>) -> Bool {
        let decided = lock.withLock { () -> Bool in
            if done { return true }
            self.continuation = continuation
            return false
        }
        if decided { continuation.resume(throwing: CancellationError()) }
        return !decided
    }

    func hold(_ work: Task<Void, Never>) {
        let cancelled = lock.withLock { () -> Bool in
            self.work = work
            return done
        }
        if cancelled { work.cancel() }
    }

    func finish(_ result: Result<(Data, URLResponse), any Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<(Data, URLResponse), any Error>? in
            done = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }

    func cancel() {
        lock.withLock { work }?.cancel()
    }
}

extension StorageTransport {
    /// Sends an upload's PUT over this transport's session as `send` does
    /// (no redirect followed, `onSent` hearing the bytes sent, `reopen`
    /// answering a request for a fresh body stream), bounded by `watchdog`:
    /// armed before the task starts, it hears every send URLSession reports,
    /// the answer's arrival and each chunk of its body. Its lapse before the
    /// answer throws `StorageStall` (never the `URLError(.cancelled)` the
    /// task's cancel produces); after the answer it ends the body's read and
    /// returns the answer as it stands.
    func sendWatched(
        _ request: URLRequest,
        watchdog: StorageWatchdog,
        onSent: (@Sendable (Int64) -> Void)?,
        reopen: (@Sendable () -> InputStream?)?
    ) async throws -> (Data, URLResponse) {
        // A data task with a delegate and no completion handler, so the
        // answer's arrival and its body are separate events: the async
        // `data(for:delegate:)` hands back nothing until the body is read.
        // The delegate is set before the task resumes, which corelibs
        // honours too.
        let delegate = WatchedStorageDelegate(watchdog: watchdog, onSent: onSent, reopen: reopen)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = delegate
                guard delegate.begin(task, continuation) else { return }
                watchdog.start { phase in delegate.lapsed(in: phase) }
                task.resume()
            }
        } onCancel: {
            watchdog.cancelledByCaller()
            delegate.cancel()
        }
    }
}

/// The largest answer body the storage hop reads: its body is never used (it
/// can echo the URL), and an answer that streams on must not keep the hop.
let storageAnswerBodyLimit = 1 << 20

/// `StorageTransport`'s delegate rules (no redirect followed: the 3xx is the
/// answer; body progress reported; a fresh body stream when URLSession asks
/// for one), plus the watchdog: it hears every send, the answer's arrival and
/// each chunk of its body. It collects the answer and resumes the task's
/// continuation once: on completion, on the watchdog's lapse, or on the
/// caller's cancellation, whichever is first.
private final class WatchedStorageDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let watchdog: StorageWatchdog
    private let onSent: (@Sendable (Int64) -> Void)?
    private let reopen: (@Sendable () -> InputStream?)?

    private let lock = NSLock()
    // Guarded by `lock`.
    private var continuation: CheckedContinuation<(Data, URLResponse), any Error>?
    private var task: URLSessionTask?
    private var done = false
    private var response: URLResponse?
    private var body = Data()

    init(
        watchdog: StorageWatchdog, onSent: (@Sendable (Int64) -> Void)?,
        reopen: (@Sendable () -> InputStream?)?
    ) {
        self.watchdog = watchdog
        self.onSent = onSent
        self.reopen = reopen
    }

    /// Holds the task and its continuation. False when the caller cancelled
    /// first: the continuation has been resumed and the task must not start.
    func begin(
        _ task: URLSessionTask, _ continuation: CheckedContinuation<(Data, URLResponse), any Error>
    ) -> Bool {
        let cancelled = lock.withLock { () -> Bool in
            if done { return true }
            self.task = task
            self.continuation = continuation
            return false
        }
        if cancelled { continuation.resume(throwing: URLError(.cancelled)) }
        return !cancelled
    }

    /// Resumes the continuation once, and cancels the task if it still runs.
    private func finish(_ result: Result<(Data, URLResponse), any Error>, cancelling: Bool) {
        let (continuation, task) = lock.withLock { () -> (CheckedContinuation<(Data, URLResponse), any Error>?, URLSessionTask?) in
            if done { return (nil, cancelling ? self.task : nil) }
            done = true
            defer { self.continuation = nil }
            return (self.continuation, cancelling ? self.task : nil)
        }
        watchdog.stop()
        continuation?.resume(with: result)
        task?.cancel()
    }

    /// The caller cancelled: URLSession's own cancellation error, which the
    /// SDK reads as the caller's.
    func cancel() {
        finish(.failure(URLError(.cancelled)), cancelling: true)
    }

    /// The watchdog lapsed. Before the answer that fails the attempt with a
    /// `StorageStall`; once the answer is in, it ends the body's read and the
    /// answer stands: the status is the result.
    func lapsed(in phase: StorageWatchdog.Phase) {
        let answer = lock.withLock { response.map { (body, $0) } }
        if phase == .receiving, let answer {
            finish(.success(answer), cancelling: true)
        } else {
            finish(.failure(StorageStall(phase: phase, after: watchdog.limit)), cancelling: true)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // The storage host doesn't get to choose a further destination for
        // the bytes: never followed, whatever the origin.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        // The watchdog hears every send, whether or not anyone asked for
        // progress.
        watchdog.sent(totalBytesSent)
        onSent?(totalBytesSent)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void
    ) {
        completionHandler(reopen?())
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.withLock { self.response = response }
        watchdog.answered()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        watchdog.progress()
        let answer = lock.withLock { () -> (Data, URLResponse)? in
            body.append(data)
            guard body.count >= storageAnswerBodyLimit, let response else { return nil }
            return (body, response)
        }
        // Enough of an answer nobody reads: the status stands.
        if let answer { finish(.success(answer), cancelling: true) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let answer = lock.withLock { response.map { (body, $0) } }
        // An answer whose body then fails stands as well: the status is the
        // result.
        if let answer {
            finish(.success(answer), cancelling: false)
        } else if let error {
            finish(.failure(error), cancelling: false)
        } else {
            finish(.failure(URLError(.badServerResponse)), cancelling: false)
        }
    }
}
