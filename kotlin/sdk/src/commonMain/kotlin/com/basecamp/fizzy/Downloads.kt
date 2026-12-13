package com.basecamp.fizzy

import com.basecamp.fizzy.generated.services.UploadsService
import com.basecamp.fizzy.http.FizzyHttpClient
import com.basecamp.fizzy.http.HeldResponse
import com.basecamp.fizzy.http.WatchFired
import com.basecamp.fizzy.http.holdOpen
import com.basecamp.fizzy.http.signedUrl
import io.ktor.client.network.sockets.ConnectTimeoutException
import io.ktor.client.request.prepareRequest
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.decodeURLPart
import io.ktor.http.isSuccess
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.ByteWriteChannel
import io.ktor.utils.io.readAvailable
import io.ktor.utils.io.writeFully
import kotlin.concurrent.Volatile
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

// ---------------------------------------------------------------------------
// The download (README "Downloads"), on the generated Uploads service.
//
// A file Fizzy serves (an attachment, an avatar) sits behind a URL on the
// API's origin that needs the client's credential and answers with a redirect
// to a signed storage URL: hop 1 is that authenticated GET, hop 2 the GET of
// the signed URL, which authenticates itself. Hop 1 goes through the client's
// auth, retry and executor; hop 2 through the storage hop's own transport (the
// upload PUT's), with nothing of the client's, bounded wherever no bytes move.
// Neither is an API operation in the spec, so this is infrastructure in the
// generated service's extension, as the upload is: it constructs no API path,
// only follows the URL it is given and the Location Fizzy answers.
// ---------------------------------------------------------------------------

/**
 * A downloaded file: its [body], read as the caller likes and closed when
 * done (closing the result closes it), with the [contentType] the answer
 * named ("" when none), its [contentLength] (-1 when unknown) and a
 * [filename]: the last segment of the requested URL's path, percent-decoded,
 * or "download" when it has none.
 */
class DownloadResult internal constructor(
    val body: DownloadBody,
    val contentType: String,
    val contentLength: Long,
    val filename: String,
) : AutoCloseable {
    override fun close() = body.close()

    override fun toString(): String = "DownloadResult(filename=$filename, contentType=$contentType, contentLength=$contentLength)"
}

/**
 * A download's bytes, streamed from the answer as they are read. Reads are
 * sequential: one at a time. The stall bound runs only inside a read of a
 * signed storage answer: time between reads is not counted, so a caller
 * may pause as long as it likes. [close] releases the connection (and
 * discards whatever is unread); call it when done, early or not.
 */
class DownloadBody internal constructor(
    private val channel: ByteReadChannel,
    private val held: HeldResponse,
    private val onClose: () -> Unit,
    /** Hop 2's: bounds each read; null for an answer from hop 1 (the API's own origin). */
    private val stall: StallBound?,
) : AutoCloseable {
    @Volatile private var closed = false
    @Volatile private var failure: Throwable? = null
    private val reading = Mutex()

    /**
     * Reads up to [length] bytes into [buffer] at [offset], suspending until at
     * least one is available, and returns how many, or -1 at the end.
     *
     * @throws FizzyException.Network when the transfer fails or stalls (no
     *   byte came within the stall bound while reading); every later read
     *   throws the same error.
     * @throws FizzyException.Usage after [close], or while another read is
     *   still waiting (that read keeps its place).
     */
    suspend fun read(buffer: ByteArray, offset: Int = 0, length: Int = buffer.size - offset): Int {
        require(offset >= 0 && length >= 0 && offset + length <= buffer.size) { "offset and length must lie within the buffer" }
        failure?.let { throw it }
        if (closed) throw FizzyException.Usage("The download's body is closed")
        if (length == 0) return 0
        if (!reading.tryLock()) {
            throw FizzyException.Usage("A download's body takes one read at a time: another read is still waiting")
        }
        try {
            return readOnce(buffer, offset, length)
        } finally {
            reading.unlock()
        }
    }

    private suspend fun readOnce(buffer: ByteArray, offset: Int, length: Int): Int {
        val n = try {
            if (stall == null) channel.readAvailable(buffer, offset, length) else stall.read { channel.readAvailable(buffer, offset, length) }
        } catch (e: FizzyException) {
            failure = e
            close()
            throw e
        } catch (e: Throwable) {
            if (!currentCoroutineContext().isActive || closed) throw e
            if (e !is Exception) throw e
            val error = FizzyException.Network("Network error", hint = "The download from ${stall?.origin ?: "the API"} failed in transit")
            failure = error
            close()
            throw error
        }
        if (n < 0) close()
        return n
    }

    /** Reads the rest of the body whole and closes it. */
    suspend fun readBytes(): ByteArray {
        val out = ArrayList<ByteArray>()
        var total = 0
        val buffer = ByteArray(BUFFER_SIZE)
        try {
            while (true) {
                val n = read(buffer)
                if (n < 0) break
                out += buffer.copyOf(n)
                total += n
            }
        } finally {
            close()
        }
        val whole = ByteArray(total)
        var at = 0
        for (chunk in out) {
            chunk.copyInto(whole, at)
            at += chunk.size
        }
        return whole
    }

    /** Copies the rest of the body to [destination] and closes it; returns the bytes copied. */
    suspend fun copyTo(destination: ByteWriteChannel): Long {
        var total = 0L
        val buffer = ByteArray(BUFFER_SIZE)
        try {
            while (true) {
                val n = read(buffer)
                if (n < 0) break
                destination.writeFully(buffer, 0, n)
                total += n
            }
        } finally {
            close()
        }
        return total
    }

    /** Releases the connection. Idempotent; never suspends. */
    override fun close() {
        if (closed) return
        closed = true
        held.close()
        onClose()
    }

    private companion object {
        const val BUFFER_SIZE = 8192
    }
}

/**
 * Hop 2's bound on a body read: [watchdog] resumed for the read, held when it
 * returns, and the read ended as a stall when it fires.
 */
internal class StallBound(val watchdog: StallWatchdog, val origin: String) {
    suspend fun read(block: suspend () -> Int): Int {
        watchdog.resume()
        var stalledIn: StoragePhase? = null
        try {
            val n = coroutineScope {
                val work = async { block() }
                // On a real dispatcher, so a test's virtual time can't fire it.
                val guard = launch(Dispatchers.Default) {
                    stalledIn = watchdog.awaitStall()
                    work.cancel(CancellationException("The download stalled"))
                }
                try {
                    work.await()
                } finally {
                    guard.cancel()
                }
            }
            if (n > 0) watchdog.progress()
            return n
        } catch (e: Throwable) {
            val phase = stalledIn
            if (phase != null && currentCoroutineContext().isActive) throw stallError(watchdog, phase, origin)
            throw e
        } finally {
            watchdog.hold()
        }
    }
}

private fun stallError(watchdog: StallWatchdog, phase: StoragePhase, origin: String) =
    FizzyException.Network("Network timeout", hint = "The download from $origin ${watchdog.describe(phase)}")

/**
 * Downloads the file behind [url], a URL Fizzy serves behind the client's
 * credential (an attachment's or an export's; not a user's avatarUrl, which
 * redirects twice): a path starting with a single
 * `/`, resolved against the client's base URL, or an absolute http(s) URL,
 * whose origin is replaced by the base URL's (its path and query kept, any
 * fragment dropped). The credential never goes anywhere but the API's origin.
 *
 * **Hop 1** is a GET of that URL carrying the client's credential and
 * User-Agent alone: no Accept, no request options, no ETag store, and no
 * redirect followed. A network error, 429, 502, 503 or 504 is resent under
 * the client's retry settings, after its Retry-After; a 500 is not. The
 * client's timeout bounds it until its answer's headers have come. Under an
 * app executor it is one execute of a request carrying the User-Agent alone,
 * whose retry policy names 429, 502, 503 and 504; when the executor followed
 * the redirect itself, its 2xx is the file. Request hooks see hop 1's URL as
 * its origin alone.
 *
 * A **redirect** is followed only to an https URL (plain http on localhost and
 * the client's [FizzyClientBuilder.developmentHttpHosts]) carrying no
 * username or password; a same-origin `/session` (sign-in) is an auth error.
 * A **2xx** is the file itself. **Hop 2** is one GET of the redirect's URL over
 * the storage hop's transport (the upload PUT's,
 * [FizzyClientBuilder.storageEngine]) with the User-Agent alone: no
 * credential, no executor, no hooks, never resent, no redirect followed. It
 * is bounded wherever no bytes move, never as a whole: 30 seconds to connect
 * (the transport's connect timeout), and two minutes for the storage service
 * to answer and, once it has, for each read of the body to get a byte. Time
 * between reads is not counted.
 *
 * No error, hook or log line renders more of the requested URL or the
 * signed one than its origin.
 *
 * @throws FizzyException.Usage for a [url] that is neither, before any request.
 * @throws FizzyException.Auth when Fizzy redirects the download to sign in.
 * @throws FizzyException.Api for a redirect refused (its status, none of its
 *   Location), a hop-2 redirect ("redirect N on the signed download hop is not
 *   followed"), a hop-2 non-2xx ("download failed with status N"), or hop 1's
 *   own status, mapped as any call's is (a 500 never retryable).
 * @throws FizzyException.Network for a transport failure, timeout or stall,
 *   naming the phase and the origin alone; retryable.
 */
suspend fun UploadsService.download(url: String): DownloadResult {
    val client = accountClient.parent
    val http = client.httpClient
    val target = downloadTarget(url, client.config.baseUrl)
    val filename = filenameOf(target)

    val held: HeldResponse = if (http.executor != null) {
        HeldResponse.whole(http.executeOnce(http.downloadRequest(target), hookUrl = displayOrigin(target)))
    } else {
        http.downloadHop(http.downloadRequest(target))
    }

    val response = held.response
    val status = response.status.value
    return when {
        status in FizzyHttpClient.REDIRECT_STATUS_CODES -> {
            val location = try {
                downloadLocation(target, status, response.headers[HttpHeaders.Location], client.config.normalizedDevelopmentHttpHosts)
            } finally {
                held.close()
            }
            client.fetchSigned(location, filename)
        }
        response.status.isSuccess() -> resultOf(response, held, filename, stall = null, onClose = {})
        else -> {
            val error = try {
                errorFromResponse(response)
            } finally {
                held.close()
            }
            throw error.neverResent500()
        }
    }
}

/**
 * A hop-1 error as the caller gets it: a 500, whether a status mapped it or an
 * engine or plugin of the app's threw it, is not retryable, since hop 1 never
 * resends one.
 */
internal fun FizzyException.neverResent500(): FizzyException =
    if (httpStatus == 500 && retryable) {
        FizzyException.Api(message ?: "Internal Server Error", 500, hint, retryable = false, requestId = requestId)
    } else {
        this
    }

private suspend fun resultOf(
    response: HttpResponse,
    held: HeldResponse,
    filename: String,
    stall: StallBound?,
    onClose: () -> Unit,
): DownloadResult {
    val channel = try {
        response.bodyAsChannel()
    } catch (e: Throwable) {
        // The caller gets no body to close.
        held.close()
        onClose()
        throw e
    }
    val body = DownloadBody(channel, held, onClose, stall)
    return DownloadResult(
        body = body,
        contentType = response.headers[HttpHeaders.ContentType] ?: "",
        contentLength = response.headers[HttpHeaders.ContentLength]?.trim()?.toLongOrNull()?.takeIf { it >= 0 } ?: -1,
        filename = filename,
    )
}

/**
 * Hop 2: one GET of the signed [url] over the storage hop's client, User-Agent
 * alone, never resent, no redirect followed. Its watchdog bounds the wait for
 * the answer and, through [StallBound], each body read.
 */
private suspend fun FizzyClient.fetchSigned(url: String, filename: String): DownloadResult {
    requireStorageTransport()
    val origin = displayOrigin(url)
    val (storage, release) = leaseStorageClient()
    val watchdog = StallWatchdog(storageBounds, download = true)
    // A bodiless GET gives no event when it has connected: the dial is bounded
    // by the transport's own connect timeout, and the wait from the first
    // byte sent to the answer by the stall bound.
    watchdog.enter(StoragePhase.AWAITING)
    var stalledIn: StoragePhase? = null
    val fired = WatchFired()
    val held = try {
        holdOpen(
            storage.prepareRequest {
                signedUrl(url)
                method = HttpMethod.Get
                headers[HttpHeaders.UserAgent] = config.userAgent
            },
            watch = { stalledIn = watchdog.awaitStall() },
            fired = fired,
            onHeaders = {
                watchdog.enter(StoragePhase.RECEIVING)
                // The clock runs only while the caller reads.
                watchdog.hold()
                false
            },
        )
    } catch (e: Throwable) {
        release()
        if (!currentCoroutineContext().isActive) throw e
        val phase = stalledIn
        throw when {
            fired.fired && phase != null -> stallError(watchdog, phase, origin)
            e !is Exception -> e
            e is ConnectTimeoutException -> FizzyException.Network(
                "Network timeout",
                hint = "The download from $origin timed out connecting after ${STORAGE_CONNECT_TIMEOUT}",
            )
            else -> FizzyException.Network("Network error", hint = "The download from $origin failed in transit")
        }
    }
    val response = held.response
    val status = response.status.value
    if (!response.status.isSuccess()) {
        // The body is not read: it is the storage service's, and may echo the signed URL.
        held.close()
        release()
        throw if (status in FizzyHttpClient.REDIRECT_STATUS_CODES) {
            FizzyException.Api("redirect $status on the signed download hop is not followed", status, retryable = false)
        } else {
            FizzyException.Api("download failed with status $status", status, retryable = false)
        }
    }
    return resultOf(response, held, filename, StallBound(watchdog, origin), onClose = release)
}

/**
 * The URL hop 1 sends to: [input] on [baseUrl]'s origin. A path starting with
 * a single `/` is appended to the origin; an absolute http(s) URL with a host
 * keeps its path and query. A fragment is dropped. Anything else is refused.
 */
internal fun downloadTarget(input: String, baseUrl: String): String {
    fun refuse(): Nothing = throw FizzyException.Usage(
        "A download URL is a path starting with \"/\" or an absolute http(s) URL on the client's base URL"
    )
    val baseRest = baseUrl.substringAfter("://")
    val baseOrigin = baseUrl.substringBefore("://") + "://" +
        baseRest.substring(0, baseRest.indexOfAny(charArrayOf('/', '?', '#')).let { if (it < 0) baseRest.length else it })
    val tail = when {
        input.isEmpty() || input.startsWith("//") -> refuse()
        input.startsWith("/") -> input
        else -> {
            val parsed = parseAbsoluteUrl(input) ?: refuse()
            if (parsed.protocol.name.lowercase() !in setOf("http", "https")) refuse()
            val rest = input.substringAfter("://")
            val at = rest.indexOfAny(charArrayOf('/', '?', '#'))
            if (at < 0) "/" else rest.substring(at).let { if (it.startsWith("/")) it else "/$it" }
        }
    }.substringBefore('#')
    if (tail.any { it.isWhitespace() || it.code < 0x20 }) refuse()
    return baseOrigin + tail
}

/**
 * The last non-empty segment of [url]'s path, percent-decoded once (as is
 * when it doesn't decode), or "download" when there is none or it would name
 * a directory: empty, ".", "..", or holding "/" or "\\".
 */
internal fun filenameOf(url: String): String {
    val rest = url.substringAfter("://")
    val at = rest.indexOf('/')
    val path = if (at < 0) "" else rest.substring(at).substringBefore('?').substringBefore('#')
    // The last non-empty segment as sent, still percent-escaped, decoded exactly once.
    val segment = path.split('/').lastOrNull { it.isNotEmpty() } ?: return "download"
    val name = try {
        segment.decodeURLPart()
    } catch (_: Exception) {
        segment
    }
    // Never a name that walks out of, or names, a directory.
    return if (name.isEmpty() || name == "." || name == ".." || '/' in name || '\\' in name) "download" else name
}

/** A host as a URL can name it: a DNS name or IPv4 address, or a bracketed IPv6 literal. */
private val PLAIN_HOST = Regex("^(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*\\.?$|^\\[[0-9A-Fa-f:.]+]$")

/**
 * Where hop 1's redirect sends the download: its Location resolved against
 * [hopUrl], when it is an https URL (http where [permitsCleartext] allows)
 * with no username or password. A same-origin `/session` is the sign-in page.
 */
internal fun downloadLocation(hopUrl: String, status: Int, location: String?, devHosts: Set<String>): String {
    fun refused(why: String): Nothing =
        throw FizzyException.Api("The download's redirect (HTTP $status) $why; not followed", status, retryable = false)
    if (location.isNullOrBlank()) refused("has no Location")
    val resolved = try {
        com.basecamp.fizzy.services.BaseService.resolveUrl(hopUrl, location.trim())
    } catch (_: Exception) {
        refused("names a Location that does not parse")
    }
    val parsed = parseAbsoluteUrl(resolved) ?: refused("names a Location that does not parse")
    if (!PLAIN_HOST.matches(parsed.host) && !PLAIN_HOST.matches("[${parsed.host}]")) refused("names a Location that does not parse")
    if (resolved.any { it.isWhitespace() || it.code < 0x20 }) refused("names a Location that does not parse")
    if (parsed.user != null || parsed.password != null || resolved.substringAfter("://").takeWhile { it != '/' && it != '?' && it != '#' }.contains('@')) {
        refused("names a Location carrying a username or password")
    }
    if (isSameOrigin(resolved, hopUrl)) {
        val path = parsed.encodedPath
        if (path == "/session" || path.startsWith("/session/")) {
            throw FizzyException.Auth(
                "Authentication failed",
                "Fizzy redirected the download to sign in: the session has expired or the credential isn't accepted",
            )
        }
    }
    when (parsed.protocol.name.lowercase()) {
        "https" -> {}
        "http" -> if (!permitsCleartext(resolved, devHosts)) refused("does not name an https URL")
        else -> refused("does not name an https URL")
    }
    return resolved
}
