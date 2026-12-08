package com.basecamp.fizzy

import com.basecamp.fizzy.generated.uploads
import io.ktor.client.engine.cio.CIO
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.client.engine.mock.respond
import io.ktor.http.headersOf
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
    private inner class Server(val answers: List<(Int) -> String>, val answerBeforeBody: Set<Int> = emptySet()) {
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
                                val n = synchronized(received) { received.size }
                                if (n in answerBeforeBody) {
                                    // Answer as soon as the head is in, then read what body comes.
                                    answers.getOrNull(n)?.invoke(n)?.let { c.getOutputStream().apply { write(it.encodeToByteArray()); flush() } }
                                }
                                val body = input.readNBytes(length)
                                val i = synchronized(received) { received += Received(head, body); received.size - 1 }
                                if (i in answerBeforeBody) continue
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
     * A file that changes between its hash and its send is not sent as other
     * bytes: grown, nothing is written past the hashed length; shrunk, the
     * request ends short of its Content-Length. Either way the upload fails as
     * usage. On a real engine, since MockEngine's body reader never finishes
     * when a body's writer throws.
     */
    @Test
    fun aFileThatChangesAfterItsHashIsNotSentAsOtherBytes() = runBlocking {
        for (replacement in listOf("hello upload, grown", "hello")) {
            val file = java.io.File.createTempFile("fizzy-upload", "-hello.txt").apply { writeBytes(data); deleteOnExit() }
            lateinit var api: Server
            api = server(
                {
                    file.writeBytes(replacement.encodeToByteArray())
                    json(created("${api.origin}/storage/TOKEN?sig=SECRET"))
                },
                { status(204) },
            )
            val client = FizzyClient { accessToken("api-token"); baseUrl = api.origin; engine = CIO.create(); enableRetry = false }
            val e = runCatching { client.forAccount("9").uploads.uploadFile(file.path, contentType = type) }.exceptionOrNull()
            client.close()
            assertTrue(e is FizzyException.Usage, "$replacement: got $e")
            val puts = api.received.drop(1)
            assertTrue(puts.none { it.body.size == 12 }, "$replacement: a whole body reached storage")
        }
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
     * opens it fails as usage, and the storage service never receives a whole
     * body: each attempt is bound to the Content-MD5 hashed before the create.
     */
    @Test
    fun aResendCannotSendOtherBytesThanWereHashed() = runBlocking {
        lateinit var api: Server
        api = server({ json(created("${api.origin}/storage/TOKEN?sig=SECRET")) }, { status(204) }, { status(204) })
        val outcome = uploadSwappingBytesOnSend(api)
        assertTrue(outcome.error is FizzyException.Usage, "expected a usage error, got ${outcome.error}")
        assertEquals(3, outcome.opens, "opens: hashed, probed, then one send, not resent")
        assertNoWholeBodyStored(api)
    }

    /**
     * The same, against a storage service that answers 204 as soon as the
     * request's head is in: the engine can then hand back that answer while
     * the body's writer is refusing. The refusal decides the upload (a CI run
     * once reported this as success), so it is never a success, never resent.
     * Run repeatedly, since which side wins is the race.
     */
    @Test
    fun anEarlyAnswerNeverOverridesTheBodysRefusal() = runBlocking {
        repeat(25) { round ->
            lateinit var api: Server
            api = Server(
                listOf({ json(created("${api.origin}/storage/TOKEN?sig=SECRET")) }, { status(204) }, { status(204) }),
                answerBeforeBody = setOf(1, 2),
            ).also { servers += it }
            val outcome = uploadSwappingBytesOnSend(api)
            val e = outcome.error
            assertTrue(
                e is FizzyException.Usage || (e is FizzyException.Api && e.httpStatus == 204 && !e.retryable),
                "round $round: expected the refusal (or a non-retryable early-answer error), got $e",
            )
            assertEquals(3, outcome.opens, "round $round opens: hashed, probed, then one send, not resent")
        }
    }

    private class SwapOutcome(val error: Throwable?, val opens: Int)

    private suspend fun uploadSwappingBytesOnSend(api: Server): SwapOutcome {
        var opens = 0
        val body = RequestBody.stream(type, 12) {
            opens++
            io.ktor.utils.io.ByteReadChannel(if (opens <= 2) data else "HELLO UPLOAD".encodeToByteArray())
        }
        val client = FizzyClient { accessToken("api-token"); baseUrl = api.origin; engine = CIO.create() }
        val e = try {
            client.forAccount("9").uploads.upload(body, "hello.txt")
            null
        } catch (e: Exception) {
            e
        } finally {
            client.close()
        }
        return SwapOutcome(e, opens)
    }

    /** Waits for the server to record the PUT, which it does once the client stops sending, then checks no whole body arrived. */
    private fun assertNoWholeBodyStored(api: Server) {
        val deadline = System.currentTimeMillis() + 2000
        while (api.received.size < 2 && System.currentTimeMillis() < deadline) Thread.sleep(10)
        val bodies = synchronized(api.received) { api.received.drop(1).map { it.body.size } }
        assertTrue(bodies.none { it == 12 }, "storage received a whole body: PUT body sizes $bodies")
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
