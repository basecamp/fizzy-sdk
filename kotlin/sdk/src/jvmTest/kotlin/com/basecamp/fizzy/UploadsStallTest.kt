package com.basecamp.fizzy

import com.basecamp.fizzy.generated.uploads
import io.ktor.client.engine.ProxyBuilder
import io.ktor.client.engine.cio.CIO
import io.ktor.client.engine.HttpClientEngine
import io.ktor.http.Url
import io.ktor.utils.io.writeFully
import io.ktor.utils.io.writer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds
import kotlin.time.TimeSource

/**
 * The storage hop's bounds on a real socket, through the storage client the
 * SDK builds by default (CIO on this classpath): bounded wherever no bytes
 * move, never as a whole.
 */
class UploadsStallTest {

    /** One request as the server read its head; the handler reads (or doesn't read) the body itself. */
    private class Head(val lines: List<String>) {
        val requestLine get() = lines.first()
        val contentLength get() = lines.drop(1)
            .firstOrNull { it.lowercase().startsWith("content-length:") }
            ?.substringAfter(':')?.trim()?.toLong() ?: 0L
    }

    private fun interface Handler {
        /** Answers one request; returns false to stop reading the connection. */
        fun handle(index: Int, head: Head, input: InputStream, output: OutputStream): Boolean
    }

    /** A loopback HTTP/1.1 server answering each request with [handlers] in turn, with a small receive buffer. */
    private inner class Server(private val handlers: List<Handler>) {
        val socket = ServerSocket().apply {
            receiveBufferSize = 16 * 1024
            bind(InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0))
        }
        val origin = "http://127.0.0.1:${socket.localPort}"
        val heads: MutableList<Head> = Collections.synchronizedList(mutableListOf())
        private val conns: MutableList<Socket> = Collections.synchronizedList(mutableListOf())

        init {
            thread(isDaemon = true) {
                runCatching {
                    while (!socket.isClosed) {
                        val conn = socket.accept().also { conns += it }
                        thread(isDaemon = true) {
                            runCatching {
                                conn.use { c ->
                                    val input = c.getInputStream()
                                    while (true) {
                                        val head = readHead(input) ?: break
                                        val i = synchronized(heads) { heads += head; heads.size - 1 }
                                        val handler = handlers.getOrNull(i) ?: Handler { _, h, inp, out ->
                                            inp.readNBytes(h.contentLength.toInt()); out.write(status(500)); true
                                        }
                                        if (!handler.handle(i, head, input, c.getOutputStream())) break
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        fun close() {
            released.countDown()
            socket.close()
            synchronized(conns) { conns.forEach { runCatching { it.close() } } }
        }
    }

    private val servers = mutableListOf<Server>()

    /** Released when the test ends: a handler holding a connection open waits on it. */
    private val released = CountDownLatch(1)

    /** Holds the connection open, answering nothing, until the test ends. */
    private fun hold() { released.await(30, TimeUnit.SECONDS) }

    /** A listener that accepts connections and never says a word on them (a black hole). */
    private inner class Silent {
        val socket = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        val port get() = socket.localPort
        /** The head of whatever each connection sent first, when it was a readable HTTP head. */
        val heads: MutableList<String> = Collections.synchronizedList(mutableListOf())
        private val conns: MutableList<Socket> = Collections.synchronizedList(mutableListOf())

        init {
            thread(isDaemon = true) {
                runCatching {
                    while (!socket.isClosed) {
                        val conn = socket.accept().also { conns += it }
                        thread(isDaemon = true) {
                            runCatching {
                                // A proxy's CONNECT is a head: record it, then answer nothing.
                                readHead(conn.getInputStream())?.let { heads += it.requestLine }
                                hold()
                            }
                        }
                    }
                }
            }
        }

        fun close() {
            socket.close()
            synchronized(conns) { conns.forEach { runCatching { it.close() } } }
        }
    }

    private val silents = mutableListOf<Silent>()

    @AfterTest
    fun closeSilents() = silents.forEach { it.close() }

    private fun silent() = Silent().also { silents += it }

    @AfterTest
    fun closeServers() = servers.forEach { it.close() }

    private fun server(vararg handlers: Handler) = Server(handlers.toList()).also { servers += it }

    private fun readHead(input: InputStream): Head? {
        val buf = ByteArrayOutputStream()
        var last4 = 0
        while (true) {
            val b = input.read()
            if (b == -1) return null
            buf.write(b)
            last4 = (last4 shl 8) or b
            if (last4 == 0x0D0A0D0A) break
        }
        return Head(buf.toString(Charsets.ISO_8859_1).trimEnd().split("\r\n"))
    }

    private fun status(code: Int) = "HTTP/1.1 $code X\r\nContent-Length: 0\r\n\r\n".encodeToByteArray()

    private fun md5(data: ByteArray) =
        java.util.Base64.getEncoder().encodeToString(java.security.MessageDigest.getInstance("MD5").digest(data))

    /** Answers the create with a direct upload to [url] for [data]. */
    private fun created(data: ByteArray, url: () -> String) = Handler { _, h, input, out ->
        input.readNBytes(h.contentLength.toInt())
        val body = """{"id":"b1","key":"k1","filename":"f.bin","content_type":"application/octet-stream",""" +
            """"byte_size":${data.size},"checksum":"${md5(data)}",""" +
            """"direct_upload":{"url":"${url()}","headers":{"Content-Type":"application/octet-stream","Content-MD5":"${md5(data)}"}},""" +
            """"signed_id":"s1","attachable_sgid":"g1"}"""
        out.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.encodeToByteArray().size}\r\n\r\n$body".encodeToByteArray())
        out.flush()
        true
    }

    /**
     * Reads the body [chunk] bytes at a time, [pauseMillis] apart (the first
     * [pacedBytes] of it only, when given; the rest as fast as it comes), then
     * answers [code].
     */
    private fun slowDrain(chunk: Int, pauseMillis: Long, code: Int = 204, pacedBytes: Long = Long.MAX_VALUE) = Handler { _, h, input, out ->
        var left = h.contentLength
        var read = 0L
        val buf = ByteArray(chunk)
        while (left > 0) {
            val n = input.read(buf, 0, minOf(chunk.toLong(), left).toInt())
            if (n < 0) return@Handler false
            left -= n
            read += n
            if (read < pacedBytes) Thread.sleep(pauseMillis)
        }
        out.write(status(code)); out.flush()
        true
    }

    /** Reads the body, then answers nothing until the test ends. */
    private val neverAnswers = Handler { _, h, input, _ ->
        input.readNBytes(h.contentLength.toInt())
        hold()
        false
    }

    /**
     * A client on the API's [api] origin whose storage PUT runs on the storage
     * client the SDK builds by default, unless [storageEngine] names one.
     */
    private fun client(
        api: Server,
        timeout: Duration = 30.seconds,
        maxRetries: Int = 1,
        bounds: StorageBounds? = null,
        storageEngine: HttpClientEngine? = null,
    ) = FizzyClient(
        BearerAuth(StaticTokenProvider("api-token")),
        FizzyConfig(baseUrl = api.origin, timeout = timeout, maxRetries = maxRetries),
        NoopHooks,
        CIO.create(),
        null,
        null,
        storageEngine,
    ).also { c -> bounds?.let { c.storageBounds = it } }

    private class Outcome(val result: Result<UploadedFile>, val took: Duration)

    private suspend fun FizzyClient.timedUpload(data: ByteArray, onProgress: UploadProgress? = null): Outcome {
        val started = TimeSource.Monotonic.markNow()
        return try {
            Outcome(
                runCatching { forAccount("9").uploads.upload(data, "f.bin", contentType = "application/octet-stream", onProgress = onProgress) },
                started.elapsedNow(),
            )
        } finally {
            close()
        }
    }

    /** The upload failed as the SDK's retryable network error, naming [phase] and no more of the URL than its origin. */
    private fun assertStalled(outcome: Outcome, phase: String) {
        val e = outcome.result.exceptionOrNull()
        assertTrue(e is FizzyException.Network, "got ${outcome.result} after ${outcome.took}")
        assertTrue(e.retryable)
        val message = e.message.orEmpty()
        assertTrue(phase in message, "the error names the phase: $message")
        for (secret in listOf("TOKEN", "SECRET")) {
            assertFalse(secret in message || secret in (e.hint ?: ""), "the error renders the signed URL: $message")
        }
    }

    /**
     * The API timeout bounds API requests, not the storage PUT: an upload
     * whose transfer runs well past it, with bytes moving all along and no
     * byte coming back until the end, succeeds. CIO runs its socket timeout
     * as a read-idle timer during the upload, so a storage client deriving
     * its socket timeout from the API's capped every upload at it.
     */
    @Test
    fun anUploadLongerThanTheApiTimeoutSucceedsWhileBytesMove() = runBlocking {
        val data = ByteArray(4 * 1024 * 1024) { (it % 251).toByte() }
        lateinit var api: Server
        api = server(created(data) { "${api.origin}/storage/TOKEN?sig=SECRET" }, slowDrain(16 * 1024, 10))
        val client = client(api, timeout = 1.seconds)
        val started = TimeSource.Monotonic.markNow()
        val result = try {
            runCatching { client.forAccount("9").uploads.upload(data, "f.bin", contentType = "application/octet-stream") }
        } finally {
            client.close()
        }
        val took = started.elapsedNow()
        assertTrue(result.isSuccess, "got ${result.exceptionOrNull()} after $took")
        assertTrue(took > 2.seconds, "the transfer must outlast the API timeout to show anything: took $took")
        assertEquals(2, api.heads.size, "one create and one PUT")
    }

    /**
     * A storage service that takes the whole PUT and never answers: the
     * attempt fails once nothing has moved for the stall bound, as a retryable
     * network error naming the wait, and is resent like any network failure.
     */
    @Test
    fun aPutTheStorageServiceNeverAnswersFailsAndIsResent() = runBlocking {
        val data = "hello upload".encodeToByteArray()
        lateinit var api: Server
        api = server(created(data) { "${api.origin}/storage/TOKEN?sig=SECRET" }, neverAnswers, neverAnswers)
        val outcome = client(api, maxRetries = 2, bounds = StorageBounds(stall = 300.milliseconds))
            .timedUpload(data)
        assertStalled(outcome, "stalled: no bytes moved for 300ms while waiting for the storage service to answer")
        assertEquals(3, api.heads.size, "one create and two PUTs: the stall was resent")
        assertTrue(outcome.took < 5.seconds, "took ${outcome.took}")
    }

    /**
     * A storage service that stops reading mid-file: once the engine's and the
     * kernel's buffers are full, no byte of the file is taken, and the attempt
     * fails naming the send.
     */
    @Test
    fun aPutWhoseBodyStopsBeingTakenFailsNamingTheSend() = runBlocking {
        val data = ByteArray(16 * 1024 * 1024)
        lateinit var api: Server
        api = server(created(data) { "${api.origin}/storage/TOKEN?sig=SECRET" }, Handler { _, _, _, _ -> hold(); false })
        val outcome = client(api, bounds = StorageBounds(stall = 500.milliseconds)).timedUpload(data)
        assertStalled(outcome, "while sending the file")
        assertTrue(outcome.took < 10.seconds, "took ${outcome.took}")
    }

    /**
     * An https storage URL on a listener that accepts the connection and never
     * answers the TLS handshake: bounded by the connect budget (dial, proxy
     * CONNECT and handshake together), named as the connect.
     */
    @Test
    fun aTlsHandshakeThatNeverCompletesFailsNamingTheConnect() = runBlocking {
        val data = "hello upload".encodeToByteArray()
        val hole = silent()
        lateinit var api: Server
        api = server(created(data) { "https://127.0.0.1:${hole.port}/storage/TOKEN?sig=SECRET" })
        val outcome = client(api, bounds = StorageBounds(stall = 30.seconds, connectBudget = 500.milliseconds))
            .timedUpload(data)
        assertStalled(outcome, "stalled: no bytes moved for 500ms while connecting to the storage service")
        assertTrue(outcome.took < 5.seconds, "took ${outcome.took}")
    }

    /**
     * A proxy that takes the CONNECT for an https storage URL and never
     * answers it. On a named CIO engine with an explicit proxy (the SDK's
     * default storage client has none, and a proxy chosen from the system
     * settings skips loopback): the proxy must have seen the CONNECT, so the
     * case can't pass by failing elsewhere.
     */
    @Test
    fun aProxyThatNeverAnswersTheConnectFailsNamingTheConnect() = runBlocking {
        val data = "hello upload".encodeToByteArray()
        val proxy = silent()
        lateinit var api: Server
        api = server(created(data) { "https://storage.invalid/storage/TOKEN?sig=SECRET" })
        val engine = CIO.create { this.proxy = ProxyBuilder.http(Url("http://127.0.0.1:${proxy.port}")) }
        val outcome = try {
            client(api, bounds = StorageBounds(stall = 30.seconds, connectBudget = 500.milliseconds), storageEngine = engine)
                .timedUpload(data)
        } finally {
            engine.close()
        }
        assertStalled(outcome, "while connecting to the storage service")
        assertEquals(listOf("CONNECT storage.invalid:443 HTTP/1.1"), proxy.heads.toList())
        assertTrue(outcome.took < 5.seconds, "took ${outcome.took}")
    }

    /**
     * Time spent reading the caller's source is not a stall: a stream that
     * takes longer than the bound between chunks still goes.
     */
    @Test
    fun aSlowSourceIsNotAStall() = runBlocking {
        val chunk = ByteArray(1024) { 7 }
        val data = ByteArray(4 * chunk.size) { 7 }
        val body = RequestBody.stream("application/octet-stream", data.size.toLong()) {
            CoroutineScope(Dispatchers.IO).writer {
                repeat(4) {
                    delay(400)
                    channel.writeFully(chunk)
                    channel.flush()
                }
            }.channel
        }
        lateinit var api: Server
        api = server(created(data) { "${api.origin}/storage/TOKEN?sig=SECRET" }, slowDrain(1024, 0))
        val client = client(api, bounds = StorageBounds(stall = 250.milliseconds))
        val started = TimeSource.Monotonic.markNow()
        val result = try {
            runCatching { client.forAccount("9").uploads.upload(body, "f.bin") }
        } finally {
            client.close()
        }
        assertTrue(result.isSuccess, "got ${result.exceptionOrNull()}")
        assertTrue(started.elapsedNow() > 2.seconds, "both reads of the source were slow")
    }

    /**
     * Once the status has come it is the upload's result: an answer whose
     * body never arrives doesn't fail the hop.
     */
    @Test
    fun anAnswerWhoseBodyNeverArrivesStillCounts() = runBlocking {
        val data = "hello upload".encodeToByteArray()
        lateinit var api: Server
        api = server(created(data) { "${api.origin}/storage/TOKEN?sig=SECRET" }, Handler { _, h, input, out ->
            input.readNBytes(h.contentLength.toInt())
            out.write("HTTP/1.1 201 Created\r\nContent-Length: 100\r\n\r\npartial".encodeToByteArray())
            out.flush()
            hold()
            false
        })
        val outcome = client(api, bounds = StorageBounds(stall = 300.milliseconds)).timedUpload(data)
        assertTrue(outcome.result.isSuccess, "got ${outcome.result.exceptionOrNull()}")
        assertTrue(outcome.took < 5.seconds, "took ${outcome.took}")
    }

    /**
     * A transfer that takes several times the stall bound succeeds while its
     * bytes keep moving. The bound is sized to the engine's buffering: CIO's
     * channel takes a chunk only once its megabyte buffer has room (about
     * 0.45 s apart at this pace), and still holds megabytes when the body
     * writer returns, so the last few megabytes are drained unpaced: the case
     * rests on the gaps mid-body, not on how much the kernel buffers.
     */
    @Test
    fun aSlowTransferLongerThanTheStallBoundSucceeds() = runBlocking {
        val data = ByteArray(16 * 1024 * 1024) { (it % 251).toByte() }
        lateinit var api: Server
        api = server(created(data) { "${api.origin}/storage/TOKEN?sig=SECRET" }, slowDrain(32 * 1024, 10, pacedBytes = 12L * 1024 * 1024))
        val marks = Collections.synchronizedList(mutableListOf<Duration>())
        val started = TimeSource.Monotonic.markNow()
        val outcome = client(api, bounds = StorageBounds(stall = 1500.milliseconds))
            .timedUpload(data) { _, _ -> marks += started.elapsedNow() }
        val gaps = marks.zipWithNext { a, b -> b - a }
        val report = "took ${outcome.took}; longest gap between chunks taken ${gaps.maxOrNull()}; " +
            "last chunk taken at ${marks.lastOrNull()}"
        assertTrue(outcome.result.isSuccess, "got ${outcome.result.exceptionOrNull()}; $report")
        assertTrue(outcome.took > 3.seconds, "the transfer must outlast the stall bound twice over: $report")
        println("aSlowTransferLongerThanTheStallBoundSucceeds: $report")
    }
}
