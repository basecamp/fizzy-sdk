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
    /// Source calls under way (a read, an open, a reopen): the clock runs
    /// again when the last of them ends.
    private var pauses = 0
    /// Whether one of them handed bytes over while others were still out.
    private var yieldedWhilePaused = false
    /// The attempt's one timer, moved on progress rather than added to, and
    /// cancelled when the watchdog stops: a fast stream of source reads
    /// never leaves deadlines queued behind it.
    private var timer: DispatchSourceTimer?
    private var made = 0
    private var armed = false
    private var stopped = false
    private var callerCancelled = false
    private var handler: (@Sendable (Phase) -> Void)?

    /// The bound a lapse in `phase` ran out: the tighter connect bound while
    /// connecting, the stall bound otherwise. What a `StorageStall` names.
    func limit(in phase: Phase) -> TimeInterval {
        if phase == .connecting, let connectLimit { return min(limit, connectLimit) }
        return limit
    }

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
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.setEventHandler { [weak self] in self?.check() }
            self.timer = timer
            made += 1
            schedule(after: currentLimit)
            timer.resume()
        }
    }

    /// Ends the watchdog; it never fires after this, and its timer is gone.
    func stop() {
        lock.withLock {
            stopped = true
            handler = nil
            timer?.cancel()
            timer = nil
        }
    }

    /// Whether the watchdog still holds a live timer (tests).
    var hasTimer: Bool { lock.withLock { timer != nil } }

    /// How many timers this watchdog has made: one per attempt (tests).
    var timersMade: Int { lock.withLock { made } }

    deinit {
        timer?.cancel()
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

    /// Stops the clock while the caller's source is read, opened, or
    /// reopened for a resend. Once the answer has arrived the body no longer
    /// holds the attempt up, so a call then pauses nothing. Calls may
    /// overlap; the clock stays stopped until the last one resumes it.
    func pause() {
        lock.withLock {
            pauses += 1
            if pauses == 1, phase < .receiving { pausedAt = DispatchTime.now().uptimeNanoseconds }
        }
    }

    /// Restarts the clock after a source call: from now when it yielded
    /// bytes (the transport has just taken them), else from where it stood,
    /// less the time spent in the source.
    func resume(yielded: Bool) {
        lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            pauses = max(pauses - 1, 0)
            if pauses > 0 {
                if yielded { yieldedWhilePaused = true }
                return
            }
            let yielded = yielded || yieldedWhilePaused
            yieldedWhilePaused = false
            guard let paused = pausedAt else {
                if yielded { last = now }
                return
            }
            last = yielded ? now : last &+ (now &- paused)
            pausedAt = nil
            if armed, !stopped { schedule(after: remaining(now: now)) }
        }
    }

    /// Stops the clock while a download's caller isn't reading its body
    /// (`UploadsService/download(_:)`): in any phase, unlike `pause()`, since
    /// the body is read once the answer has come. A read that has to wait
    /// for the network starts it again (`release()`).
    func hold() {
        lock.withLock {
            if pausedAt == nil { pausedAt = DispatchTime.now().uptimeNanoseconds }
        }
    }

    /// Restarts the clock after `hold()`: the time held is not counted, and
    /// bytes that arrived while it was held count as progress from now.
    func release() {
        lock.withLock {
            guard let paused = pausedAt else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            last = last >= paused ? now : last &+ (now &- paused)
            pausedAt = nil
            if armed, !stopped { schedule(after: remaining(now: now)) }
        }
    }

    /// Runs `body`, a call into the caller's source that hands over no
    /// bytes (opening it, or making a fresh one), with the clock stopped.
    func excluding<T>(_ body: () throws -> T) rethrows -> T {
        pause()
        defer { resume(yielded: false) }
        return try body()
    }

    // MARK: Called with `lock` held

    private var currentLimit: TimeInterval { limit(in: phase) }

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

    /// Moves the one timer's deadline: a check already due runs once more
    /// and finds the clock where it now stands.
    private func schedule(after seconds: TimeInterval) {
        timer?.schedule(deadline: .now() + max(seconds, 0), leeway: .milliseconds(10))
    }

    // MARK: -

    /// A scheduled check: fires when the limit has lapsed since the last
    /// progress, else checks again when it would. A stall is recorded only
    /// while the caller has not cancelled: once they have, theirs stands.
    private func check() {
        let fire: (@Sendable (Phase) -> Void, Phase)? = lock.withLock {
            guard armed, !stopped, pausedAt == nil, !callerCancelled else { return nil }
            let left = remaining(now: DispatchTime.now().uptimeNanoseconds)
            if left > 0 {
                schedule(after: left)
                return nil
            }
            stopped = true
            timer?.cancel()
            timer = nil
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
    try await sendWatched(watchdog: watchdog) { try await transport.data(for: request) }
}

/// Runs `send` raced against `watchdog`, as `sendWatched(_:over:watchdog:)`
/// does: for any send whose answer and end the SDK can't see apart, which
/// includes its own storage session where its task delegate doesn't hear
/// them (`StorageTransport.delegatesAnswer`).
func sendWatched(
    watchdog: StorageWatchdog, _ send: @escaping @Sendable () async throws -> (Data, URLResponse)
) async throws -> (Data, URLResponse) {
    let race = StorageRace()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            guard race.begin(continuation) else { return }
            let work = Task {
                do {
                    race.finish(.success(try await send()))
                } catch {
                    race.finish(.failure(error))
                }
            }
            race.hold(work)
            watchdog.start { phase in
                race.finish(.failure(StorageStall(phase: phase, after: watchdog.limit(in: phase))))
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
        // Only where the task's delegate hears them (`delegatesAnswer`):
        // corelibs routes the answer and the task's end to the session's
        // delegate, so there the upload races `send` instead.
        let delegate = WatchedStorageDelegate(watchdog: watchdog, onSent: onSent, reopen: reopen)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = delegate
                // Refused when the caller cancelled first; the task is then
                // cancelled, never left suspended in the session.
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
final class WatchedStorageDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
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
    /// first: the continuation has been resumed and the task cancelled, so a
    /// task that never starts doesn't stay registered in the session.
    func begin(
        _ task: URLSessionTask, _ continuation: CheckedContinuation<(Data, URLResponse), any Error>
    ) -> Bool {
        let cancelled = lock.withLock { () -> Bool in
            if done { return true }
            self.task = task
            self.continuation = continuation
            return false
        }
        if cancelled {
            task.cancel()
            continuation.resume(throwing: URLError(.cancelled))
        }
        return !cancelled
    }

    /// Resumes the continuation once, and cancels the task if it still runs.
    /// `decide` runs under the lock that stores the answer, so the result
    /// it picks is the state as it stands when the attempt ends.
    private func finish(
        cancelling: Bool, _ decide: () -> Result<(Data, URLResponse), any Error>
    ) {
        let (continuation, result, task) = lock.withLock {
            () -> (CheckedContinuation<(Data, URLResponse), any Error>?, Result<(Data, URLResponse), any Error>?, URLSessionTask?) in
            let task = cancelling ? self.task : nil
            if done { return (nil, nil, task) }
            done = true
            defer { self.continuation = nil }
            return (self.continuation, decide(), task)
        }
        watchdog.stop()
        if let continuation, let result { continuation.resume(with: result) }
        task?.cancel()
    }

    /// The caller cancelled: URLSession's own cancellation error, which the
    /// SDK reads as the caller's.
    func cancel() {
        finish(cancelling: true) { .failure(URLError(.cancelled)) }
    }

    /// The watchdog lapsed. Before the answer that fails the attempt with a
    /// `StorageStall`; once the answer is in, it ends the body's read and the
    /// answer stands: the status is the result. Which of the two is decided
    /// under the lock the answer is stored under, not from `phase`: a lapse
    /// the watchdog read before the answer arrived (it advances after the
    /// answer is stored) still loses to it.
    func lapsed(in phase: StorageWatchdog.Phase) {
        finish(cancelling: true) {
            if let response { return .success((body, response)) }
            return .failure(StorageStall(phase: phase, after: watchdog.limit(in: phase)))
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
        // Making a fresh stream (a stat, an open, the caller's opener) is
        // the source's time, not the network's: the clock stops for it.
        completionHandler(watchdog.excluding { reopen?() })
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        // Stored before the watchdog advances: from here a lapse, whatever
        // phase it read, ends in this answer (`lapsed(in:)`).
        lock.withLock { self.response = response }
        watchdog.answered()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        watchdog.progress()
        let full = lock.withLock { () -> Bool in
            body.append(data)
            return body.count >= storageAnswerBodyLimit && response != nil
        }
        // Enough of an answer nobody reads: the status stands.
        if full { finish(cancelling: true) { answer ?? .failure(URLError(.badServerResponse)) } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        // An answer whose body then fails stands as well: the status is the
        // result.
        finish(cancelling: false) { answer ?? .failure(error ?? URLError(.badServerResponse)) }
    }

    /// The answer as it stands, if its status has come. With `lock` held.
    private var answer: Result<(Data, URLResponse), any Error>? {
        response.map { .success((body, $0)) }
    }
}
