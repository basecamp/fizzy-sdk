package com.basecamp.fizzy

import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.time.Duration
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds
import kotlin.time.TimeMark
import kotlin.time.TimeSource

// ---------------------------------------------------------------------------
// The storage hop's bounds (README "Uploads"). Every phase of the PUT in which
// no bytes move is bounded; the transfer as a whole is not, so a large file on
// a slow link still goes. Ktor's HttpTimeout bounds the TCP dial
// (STORAGE_CONNECT_TIMEOUT); the rest is [StallWatchdog]'s, one per attempt.
// ---------------------------------------------------------------------------

/** The TCP dial: the storage client's HttpTimeout connectTimeoutMillis. */
internal val STORAGE_CONNECT_TIMEOUT: Duration = 30.seconds

/** The TLS handshake the target allows on top of the dial. No Ktor engine has a knob for it alone. */
internal val STORAGE_TLS_HANDSHAKE_TIMEOUT: Duration = 10.seconds

/**
 * Everything before the engine asks for the file's first byte: the dial, a
 * proxy's CONNECT, the TLS handshake and the request head. One budget, since
 * Ktor separates none of them but the dial.
 */
internal val STORAGE_CONNECT_BUDGET: Duration = STORAGE_CONNECT_TIMEOUT + STORAGE_TLS_HANDSHAKE_TIMEOUT

/**
 * How long the PUT may go with no bytes moving before it fails as a network
 * timeout: no byte of the file taken by the engine, or no answer once the
 * file is sent.
 */
internal val STORAGE_STALL_TIMEOUT: Duration = 2.minutes

/**
 * A client's storage bounds: the constants above, which only a test or the
 * conformance runner shortens (testing.setStorageStallTimeoutForConformance).
 */
internal class StorageBounds(
    val stall: Duration = STORAGE_STALL_TIMEOUT,
    val connectBudget: Duration = STORAGE_CONNECT_BUDGET,
)

/** How far a storage PUT attempt has got. Phases only advance. */
internal enum class StoragePhase(val description: String, val downloadDescription: String) {
    CONNECTING("connecting to the storage service", "connecting to the storage service"),
    SENDING("sending the file", "sending the request"),
    AWAITING("waiting for the storage service to answer", "waiting for the storage service to answer"),
    RECEIVING("reading the storage service's answer", "reading the file from the storage service"),
}

/**
 * Fails one storage PUT attempt when no bytes move for its bound: [awaitStall]
 * returns the phase the attempt stalled in, and the caller cancels the attempt.
 *
 * Until the engine asks for the body it is a deadline of
 * [StorageBounds.connectBudget] from the attempt's start (dial, proxy CONNECT,
 * TLS, request head). From then on it is [StorageBounds.stall] from the last
 * progress: each chunk the engine takes, and each phase reached. Time spent in
 * the caller's code (opening or reading their source, their progress
 * callback) is not counted ([pause]/[resume]), so a slow source is never taken
 * for a stalled network. Once the body is written it stays armed until the
 * answer arrives: the engine still holds buffered bytes when the body writer
 * returns, so there is no point at which "sent" is known.
 *
 * Its clock is [TimeSource.Monotonic], and [awaitStall] is meant to run on a
 * real dispatcher, so a test dispatcher's virtual time cannot fire it early.
 */
internal class StallWatchdog(
    private val bounds: StorageBounds,
    /** A download's hop 2 (Downloads.kt), whose phases are named for a GET: it sends no file. */
    private val download: Boolean = false,
) {
    private val mutex = Mutex()
    private val wake = Channel<Unit>(Channel.CONFLATED)

    private var phase = StoragePhase.CONNECTING

    /** The last progress, shifted past time spent in the caller's code. */
    private var last: TimeMark = TimeSource.Monotonic.markNow()

    /** When the current call into the caller's code began; null when none is under way. */
    private var pausedAt: TimeMark? = null

    /** The bound of the phase the attempt is in. */
    private fun limit(): Duration = if (phase == StoragePhase.CONNECTING) bounds.connectBudget else bounds.stall

    /** The stall's description: how long nothing moved, while doing what. */
    fun describe(stalledIn: StoragePhase): String {
        val after = if (stalledIn == StoragePhase.CONNECTING) bounds.connectBudget else bounds.stall
        return "stalled: no bytes moved for $after while ${phaseName(stalledIn)}"
    }

    /** What the attempt was doing in [phase], as an error names it. */
    fun phaseName(phase: StoragePhase): String = if (download) phase.downloadDescription else phase.description

    /** The phase the attempt is in. */
    suspend fun current(): StoragePhase = mutex.withLock { phase }

    /** Bytes moved: the engine took a chunk. */
    suspend fun progress() = mutex.withLock { last = TimeSource.Monotonic.markNow() }

    /** The attempt reached [next], which counts as progress. A phase already passed is ignored. */
    suspend fun enter(next: StoragePhase) {
        mutex.withLock {
            if (next > phase) {
                phase = next
                last = TimeSource.Monotonic.markNow()
                // Once the answer has come, the request body no longer holds the attempt up.
                if (next >= StoragePhase.RECEIVING) pausedAt = null
            }
        }
        wake.trySend(Unit)
    }

    /** Runs [block], the caller's code, with the clock stopped. */
    suspend inline fun <T> paused(block: () -> T): T {
        pause()
        try {
            return block()
        } finally {
            resume()
        }
    }

    suspend fun pause() = mutex.withLock {
        if (phase < StoragePhase.RECEIVING) pausedAt = TimeSource.Monotonic.markNow()
    }

    /**
     * Stops the clock while a download's caller isn't reading its body: in any
     * phase, unlike [pause], since the body is read once the answer has come.
     * Each read [resume]s it, and holds it again when the read returns.
     */
    suspend fun hold() = mutex.withLock {
        if (pausedAt == null) pausedAt = TimeSource.Monotonic.markNow()
    }

    /** Restarts the clock where it stood, less the time spent in the caller's code. */
    suspend fun resume() {
        mutex.withLock {
            val since = pausedAt ?: return@withLock
            last += since.elapsedNow()
            pausedAt = null
        }
        wake.trySend(Unit)
    }

    /** Suspends until no bytes have moved for the phase's bound, and returns that phase. */
    suspend fun awaitStall(): StoragePhase {
        while (true) {
            var stalledIn: StoragePhase? = null
            val wait: Duration? = mutex.withLock {
                if (pausedAt != null) {
                    null
                } else {
                    val remaining = limit() - last.elapsedNow()
                    if (!remaining.isPositive()) stalledIn = phase
                    remaining
                }
            }
            stalledIn?.let { return it }
            // Any phase change or resume wakes it to recompute: entering a
            // phase can shorten the bound (the connect budget is longer than
            // the stall bound a test sets).
            if (wait == null) wake.receive() else withTimeoutOrNull(wait) { wake.receive() }
        }
    }
}
