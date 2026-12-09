package com.basecamp.fizzy

import com.basecamp.fizzy.generated.uploads
import io.ktor.client.engine.cio.CIO
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.client.engine.mock.respond
import io.ktor.http.headersOf
import io.ktor.utils.io.jvm.javaio.toByteReadChannel
import kotlinx.coroutines.runBlocking
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.util.Collections
import kotlin.concurrent.thread
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The storage PUT as bytes on a socket, through a real engine (CIO): what
 * MockEngine cannot show, that the request is framed by an exact
 * Content-Length (never chunked), carries the create's Content-Type byte for
 * byte, and nothing the SDK's own stack adds (credentials, Accept-Charset).
 */
class UploadsWireTest {

    private class Received(val head: List<String>, val body: ByteArray) {
        val requestLine get() = head.first()
        fun header(name: String): String? =
            head.drop(1).firstOrNull { it.substringBefore(':').trim().equals(name, ignoreCase = true) }?.substringAfter(':')?.trim()
        fun names(): Set<String> = head.drop(1).map { it.substringBefore(':').trim().lowercase() }.toSet()
    }

    /** A one-connection-at-a-time HTTP/1.1 server answering each request from [answers] in turn. */
    private inner class Server(val answers: List<(Int) -> String>) {
        val socket = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        val origin = "http://127.0.0.1:${socket.localPort}"
        val received: MutableList<Received> = Collections.synchronizedList(mutableListOf())
        private val worker = thread(isDaemon = true) {
            runCatching {
                while (!socket.isClosed) {
                    val conn = socket.accept()
                    thread(isDaemon = true) {
                        conn.use { c ->
                            val input = c.getInputStream()
                            while (true) {
                                val head = readHead(input) ?: break
                                val length = head.drop(1)
                                    .firstOrNull { it.lowercase().startsWith("content-length:") }
                                    ?.substringAfter(':')?.trim()?.toInt() ?: 0
                                val body = input.readNBytes(length)
                                val i = synchronized(received) { received += Received(head, body); received.size - 1 }
                                val answer = answers.getOrNull(i)?.invoke(i) ?: status(500)
                                if (answer == HANG_UP) break
                                c.getOutputStream().apply { write(answer.encodeToByteArray()); flush() }
                            }
                        }
                    }
                }
            }
        }

        fun close() = socket.close()
    }

    private val servers = mutableListOf<Server>()

    /** An answer that closes the connection instead. */
    private val HANG_UP = "<hang up>"

    @AfterTest
    fun closeServers() = servers.forEach { it.close() }

    private fun server(vararg answers: (Int) -> String) = Server(answers.toList()).also { servers += it }

    private fun readHead(input: InputStream): List<String>? {
        val buf = ByteArrayOutputStream()
        var last4 = 0
        while (true) {
            val b = input.read()
            if (b == -1) return null
            buf.write(b)
            last4 = (last4 shl 8) or b
            if (last4 == 0x0D0A0D0A) break
        }
        return buf.toString(Charsets.ISO_8859_1).trimEnd().split("\r\n")
    }

    private fun status(code: Int, headers: String = "") =
        "HTTP/1.1 $code X\r\nContent-Length: 0\r\n$headers\r\n"

    private fun json(body: String) =
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.encodeToByteArray().size}\r\n\r\n$body"

    private val data = "hello upload".encodeToByteArray()
    private val md5 = "u5DT3gEmPtJ7lZyy7/An+Q=="
    private val type = "text/plain;charset=utf-8"

    private fun created(url: String) =
        """{"id":"b1","key":"k1","filename":"hello.txt","content_type":"$type","byte_size":12,"checksum":"$md5",""" +
            """"direct_upload":{"url":"$url","headers":{"Content-Type":"$type","Content-MD5":"$md5"}},""" +
            """"signed_id":"s1","attachable_sgid":"g1"}"""

    @Test
    fun thePutIsFramedByAnExactLengthAndCarriesOnlyTheGivenHeaders() = runBlocking {
        lateinit var api: Server
        api = server({ json(created("${api.origin}/rails/active_storage/disk/TOKEN/hello.txt?sig=SECRET")) }, { status(204) })
        val client = FizzyClient { accessToken("api-token"); baseUrl = api.origin; engine = CIO.create() }
        try {
            client.forAccount("9").uploads.upload(data, "hello.txt", contentType = type)
        } finally {
            client.close()
        }
        assertEquals(2, api.received.size)
        val put = api.received[1]
        assertEquals("PUT /rails/active_storage/disk/TOKEN/hello.txt?sig=SECRET HTTP/1.1", put.requestLine)
        assertEquals("12", put.header("Content-Length"))
        assertNull(put.header("Transfer-Encoding"))
        assertEquals(type, put.header("Content-Type"))
        assertEquals(md5, put.header("Content-MD5"))
        assertNull(put.header("Authorization"))
        assertNull(put.header("Cookie"))
        assertNull(put.header("Accept-Charset"))
        assertContentEquals(data, put.body)
        assertTrue(
            put.names() - setOf("host", "content-length", "content-type", "content-md5", "user-agent", "accept", "connection") == emptySet<String>(),
            "unexpected headers: ${put.names()}",
        )
    }

    @Test
    fun aRedirectIsNotFollowedOnARealEngine() = runBlocking {
        lateinit var api: Server
        api = server(
            { json(created("${api.origin}/storage/TOKEN?sig=SECRET")) },
            { status(307, "Location: ${api.origin}/elsewhere\r\n") },
        )
        val client = FizzyClient { accessToken("api-token"); baseUrl = api.origin; engine = CIO.create() }
        val e = runCatching { client.forAccount("9").uploads.upload(data, "hello.txt") }.exceptionOrNull()
        client.close()
        assertTrue(e is FizzyException.Api && e.httpStatus == 307, "got $e")
        assertEquals(2, api.received.size)
    }

    /**
     * Storage as Disk and S3 answer it: 204 only when the body has the
     * Content-Length and Content-MD5 the request was signed with, else 422.
     */
    private fun Server.checking(i: Int): String {
        val put = received[i]
        val sentMd5 = java.util.Base64.getEncoder().encodeToString(java.security.MessageDigest.getInstance("MD5").digest(put.body))
        val whole = put.header("Content-Length")?.toIntOrNull() == put.body.size
        return if (whole && sentMd5 == put.header("Content-MD5")) status(204) else status(422)
    }

    private fun changedFile(replacement: ByteArray): Pair<java.io.File, Server> {
        val file = java.io.File.createTempFile("fizzy-upload", "-hello.txt").apply { writeBytes(data); deleteOnExit() }
        lateinit var server: Server
        server = Server(listOf(
            {
                file.writeBytes(replacement)
                json(created("${server.origin}/storage/TOKEN?sig=SECRET"))
            },
            { i -> server.checking(i) },
            { i -> server.checking(i) },
        )).also { servers += it }
        return file to server
    }

    private suspend fun uploadPath(api: Server, path: String): Result<UploadedFile> {
        val client = FizzyClient { accessToken("api-token"); baseUrl = api.origin; engine = CIO.create() }
        return try {
            runCatching { client.forAccount("9").uploads.uploadFile(path, contentType = type) }
        } finally {
            client.close()
        }
    }

    /**
     * A file edited to other bytes of the same length after its hash is sent,
     * and the storage service refuses it (422): the SDK surfaces that refusal
     * with its hint, sends one PUT, and reports no file.
     */
    @Test
    fun aFileChangedAfterItsHashIsRefusedByStorageAndNotResent() = runBlocking {
        val (file, api) = changedFile("HELLO UPLOAD".encodeToByteArray())
        val result = uploadPath(api, file.path)
        val e = result.exceptionOrNull()
        assertTrue(e is FizzyException && e.httpStatus == 422, "got ${result}")
        assertEquals(HINT_STORAGE_MISMATCH, e.hint)
        assertEquals(2, api.received.size, "one PUT, not resent")
    }

    /** A file grown after its hash: exactly the hashed number of bytes go, never more, and storage checks them. */
    @Test
    fun aGrownFileSendsExactlyTheHashedLength() = runBlocking {
        // Its first 12 bytes are still the hashed ones: storage accepts them.
        val (same, sameApi) = changedFile("hello upload, grown".encodeToByteArray())
        val stored = uploadPath(sameApi, same.path)
        assertTrue(stored.isSuccess, "got $stored")
        assertEquals(2, sameApi.received.size)
        assertContentEquals(data, sameApi.received[1].body)
        assertEquals("12", sameApi.received[1].header("Content-Length"))
        // Other first bytes: still 12 sent, and storage refuses them.
        val (other, otherApi) = changedFile("HELLO UPLOAD, grown".encodeToByteArray())
        val e = uploadPath(otherApi, other.path).exceptionOrNull()
        assertTrue(e is FizzyException && e.httpStatus == 422, "got $e")
        assertEquals(2, otherApi.received.size)
        assertContentEquals("HELLO UPLOAD".encodeToByteArray(), otherApi.received[1].body)
    }

    /**
     * A file shrunk after its hash ends the request short of its Content-Length:
     * a usage error, never a network error, and not resent.
     */
    @Test
    fun aShrunkFileIsAUsageErrorAndNotResent() = runBlocking {
        val (file, api) = changedFile("hello".encodeToByteArray())
        val e = uploadPath(api, file.path).exceptionOrNull()
        assertTrue(e is FizzyException.Usage, "got $e")
        assertTrue("gave only 5 bytes" in e.message!!, e.message)
        assertTrue(api.received.drop(1).none { it.body.size == 12 }, "a whole body reached storage")
        assertTrue(api.received.size <= 2, "resent: ${api.received.size}")
    }

    private fun renderings(e: Throwable): String = generateSequence(e) { it.cause }.joinToString("\n") {
        "${it.message}\n$it\n${(it as? FizzyException)?.hint}\n${it.stackTraceToString()}"
    }

    @Test
    fun realTransportFailuresAreNetworkErrorsThatNeverRenderTheUrl() = runBlocking {
        val closed = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).let { val port = it.localPort; it.close(); port }
        lateinit var api: Server
        api = server(
            { json(created("http://127.0.0.1:$closed/storage/TOKEN?sig=SECRET")) },
            { json(created("${api.origin}/storage/TOKEN?sig=SECRET")) },
            { HANG_UP },
            { HANG_UP },
        )
        // Refused, then a server that hangs up on the PUT mid-request.
        for (round in 0..1) {
            val client = FizzyClient { accessToken("api-token"); baseUrl = api.origin; engine = CIO.create(); maxRetries = 2 }
            val e = runCatching { client.forAccount("9").uploads.upload(data, "hello.txt") }.exceptionOrNull()
            client.close()
            assertTrue(e is FizzyException.Network, "round $round: got $e")
            val text = renderings(e!!)
            assertFalse("TOKEN" in text || "SECRET" in text, "round $round rendered the URL: $text")
        }
    }

    @Test
    fun aThrowingProgressCallbackEndsTheUploadAsItself() = runBlocking {
        lateinit var api: Server
        api = server({ json(created("${api.origin}/storage/TOKEN?sig=SECRET")) }, { status(204) }, { status(204) })
        class Stop : RuntimeException("stop")
        val client = FizzyClient { accessToken("api-token"); baseUrl = api.origin; engine = CIO.create() }
        val e = runCatching {
            client.forAccount("9").uploads.upload(data, "hello.txt", onProgress = { sent, _ -> if (sent > 0) throw Stop() })
        }.exceptionOrNull()
        client.close()
        assertTrue(e is Stop, "got $e")
        assertTrue(api.received.size <= 2, "resent after the caller's own failure: ${api.received.size}")
    }

    @Test
    fun byDefaultThePutNeverRunsOnTheCallersClientOrEngine() = runBlocking {
        val storage = server({ status(204) })
        var apiRequests = 0
        val appClient = io.ktor.client.HttpClient(
            io.ktor.client.engine.mock.MockEngine { _ ->
                apiRequests++
                respond(
                    created("${storage.origin}/rails/active_storage/disk/TOKEN/hello.txt"),
                    io.ktor.http.HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
            },
        ) {
            install(io.ktor.client.plugins.DefaultRequest) { headers.append("X-App-Session", "app-secret") }
        }
        val client = FizzyClient { accessToken("api-token"); baseUrl = "https://fizzy.do"; httpClient = appClient }
        try {
            client.forAccount("9").uploads.upload(data, "hello.txt", contentType = type)
        } finally {
            client.close()
            appClient.close()
        }
        assertEquals(1, apiRequests, "the app's engine saw the create alone")
        assertEquals(1, storage.received.size)
        val put = storage.received[0]
        assertNull(put.header("X-App-Session"))
        assertNull(put.header("Authorization"))
        assertContentEquals(data, put.body)
    }

    /**
     * A stream whose factory gives other bytes of the same length when the PUT
     * opens it is refused by storage (422, with its hint), sent once.
     */
    @Test
    fun aStreamGivingOtherBytesOnSendIsRefusedByStorageAndNotResent() = runBlocking {
        lateinit var api: Server
        api = server({ json(created("${api.origin}/storage/TOKEN?sig=SECRET")) }, { i -> api.checking(i) }, { i -> api.checking(i) })
        var opens = 0
        val body = RequestBody.stream(type, 12) {
            opens++
            io.ktor.utils.io.ByteReadChannel(if (opens <= 2) data else "HELLO UPLOAD".encodeToByteArray())
        }
        val e = uploadBody(api, body)
        assertTrue(e is FizzyException && e.httpStatus == 422, "got $e")
        assertEquals(HINT_STORAGE_MISMATCH, e.hint)
        assertEquals(3, opens, "opens: hashed, probed, then one send, not resent")
        assertEquals(2, api.received.size)
    }

    /** A source that fails as it is read for the PUT: a usage error, not a network error, and not resent. */
    @Test
    fun aSourceReadErrorOnSendIsAUsageErrorAndNotResent() = runBlocking {
        lateinit var api: Server
        api = server({ json(created("${api.origin}/storage/TOKEN?sig=SECRET")) }, { status(204) }, { status(204) })
        var opens = 0
        val body = RequestBody.stream(type, 12) {
            opens++
            if (opens <= 2) {
                io.ktor.utils.io.ByteReadChannel(data)
            } else {
                val failing = object : InputStream() {
                    var given = 0
                    override fun read(): Int = if (given < 5) data[given++].toInt() and 0xff else throw java.io.IOException("disk gone")
                }
                failing.toByteReadChannel()
            }
        }
        val e = uploadBody(api, body)
        assertTrue(e is FizzyException.Usage, "got $e")
        assertTrue("could not be read to send it" in e.message!!, e.message)
        assertEquals(3, opens, "opens: hashed, probed, then one send, not resent")
        assertTrue(api.received.size <= 2, "resent: ${api.received.size}")
    }

    /**
     * A stream factory that throws CancellationException when the PUT reopens it
     * (no one cancelled the upload): the source's failure, a usage error, not a
     * network error resent as one.
     */
    @Test
    fun aSourceCancellingItsOwnReopenIsASourceFailureAndNotResent() = runBlocking {
        lateinit var api: Server
        api = server({ json(created("${api.origin}/storage/TOKEN?sig=SECRET")) }, { status(204) }, { status(204) })
        var opens = 0
        val body = RequestBody.stream(type, 12) {
            opens++
            if (opens <= 2) io.ktor.utils.io.ByteReadChannel(data) else throw kotlin.coroutines.cancellation.CancellationException("producer cancelled")
        }
        val e = uploadBody(api, body)
        assertTrue(e is FizzyException.Usage, "got $e")
        assertTrue("could not be opened again to send it" in e.message!!, e.message)
        assertEquals(3, opens, "opens: hashed, probed, then one send, not resent")
        assertTrue(api.received.size <= 2, "resent: ${api.received.size}")
    }

    /**
     * A stream whose producer cancels itself partway through the PUT's read:
     * the source's failure, a usage error, not resent as a network error.
     */
    @Test
    fun aSourceCancellingItsOwnReadIsASourceFailureAndNotResent() = runBlocking {
        lateinit var api: Server
        api = server({ json(created("${api.origin}/storage/TOKEN?sig=SECRET")) }, { status(204) }, { status(204) })
        var opens = 0
        val body = RequestBody.stream(type, 12) {
            opens++
            if (opens <= 2) io.ktor.utils.io.ByteReadChannel(data) else SelfCancelling(data.copyOf(5))
        }
        val e = uploadBody(api, body)
        assertTrue(e is FizzyException.Usage, "got $e")
        assertTrue("could not be read to send it" in e.message!!, e.message)
        assertEquals(3, opens, "opens: hashed, probed, then one send, not resent")
        assertTrue(api.received.size <= 2, "resent: ${api.received.size}")
    }

    /** Gives [given], then throws CancellationException as its producer cancels itself. */
    @OptIn(io.ktor.utils.io.InternalAPI::class)
    private class SelfCancelling(given: ByteArray) : io.ktor.utils.io.ByteReadChannel {
        private val inner = io.ktor.utils.io.ByteReadChannel(given)
        override val closedCause: Throwable? get() = null
        override val isClosedForRead: Boolean get() = false
        override val readBuffer get() = inner.readBuffer
        override suspend fun awaitContent(min: Int): Boolean =
            if (!inner.readBuffer.exhausted()) true else throw kotlin.coroutines.cancellation.CancellationException("producer cancelled")
        override fun cancel(cause: Throwable?) = inner.cancel(cause)
    }

    /** An empty upload sends an explicit empty body, Content-Length: 0, and a 204 is success. */
    @Test
    fun anEmptyUploadSendsAZeroLengthBody() = runBlocking {
        lateinit var api: Server
        val emptyMd5 = "1B2M2Y8AsgTpgAmY7PhCfg=="
        api = server(
            { json(created("${api.origin}/storage/TOKEN?sig=SECRET").replace(md5, emptyMd5).replace("\"byte_size\":12", "\"byte_size\":0")) },
            { status(204) },
        )
        val client = FizzyClient { accessToken("api-token"); baseUrl = api.origin; engine = CIO.create() }
        val file = try {
            client.forAccount("9").uploads.upload(ByteArray(0), "empty.txt", contentType = type)
        } finally {
            client.close()
        }
        assertEquals(0L, file.byteSize)
        assertEquals(2, api.received.size)
        assertEquals("0", api.received[1].header("Content-Length"))
        assertNull(api.received[1].header("Transfer-Encoding"))
        assertEquals(0, api.received[1].body.size)
    }

    private suspend fun uploadBody(api: Server, body: RequestBody): Throwable? {
        val client = FizzyClient { accessToken("api-token"); baseUrl = api.origin; engine = CIO.create() }
        return try {
            client.forAccount("9").uploads.upload(body, "hello.txt")
            null
        } catch (e: Exception) {
            e
        } finally {
            client.close()
        }
    }

    @Test
    fun underAnAppExecutorThePutGoesAroundItWithNoCredential() = runBlocking {
        val storage = server({ status(204) })
        val seen = mutableListOf<ExecutorRequest>()
        val client = FizzyClient {
            accessToken("api-token")
            baseUrl = storage.origin
            executor = RequestExecutor { request ->
                seen += request
                ExecutorResponse(
                    200,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                    created("${storage.origin}/rails/active_storage/disk/TOKEN/hello.txt").encodeToByteArray(),
                )
            }
        }
        try {
            client.forAccount("9").uploads.upload(data, "hello.txt", contentType = type)
        } finally {
            client.close()
        }
        assertEquals(1, seen.size, "the executor sent the create alone")
        assertEquals(1, storage.received.size)
        val put = storage.received[0]
        assertTrue(put.requestLine.startsWith("PUT "))
        assertNull(put.header("Authorization"))
        assertNull(put.header("Cookie"))
        assertEquals("12", put.header("Content-Length"))
        assertFalse("api-token" in put.head.joinToString("\n"))
    }
}
