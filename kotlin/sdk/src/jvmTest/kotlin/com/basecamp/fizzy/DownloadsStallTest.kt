package com.basecamp.fizzy

import com.basecamp.fizzy.generated.uploads
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.TimeSource

/**
 * Hop 2's bounds on a real socket, through the storage client the SDK builds
 * by default (CIO on this classpath): bounded wherever no bytes move, never
 * as a whole, and only while the caller is reading.
 */
class DownloadsStallTest {

    private val stall = 500.milliseconds
    private val base = "https://fizzy.do"
    private val released = CountDownLatch(1)
    private val sockets: MutableList<java.io.Closeable> = Collections.synchronizedList(mutableListOf())

    @AfterTest
    fun close() {
        released.countDown()
        synchronized(sockets) { sockets.forEach { runCatching { it.close() } } }
    }

    /** A loopback server answering the first request with [answer], which writes what it likes. */
    private fun server(answer: (OutputStream) -> Unit): String {
        val socket = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1")).also { sockets += it }
        thread(isDaemon = true) {
            runCatching {
                val conn: Socket = socket.accept().also { sockets += it }
                readHead(conn.getInputStream())
                answer(conn.getOutputStream())
            }
        }
        return "http://127.0.0.1:${socket.localPort}"
    }

    private fun readHead(input: InputStream) {
        var last4 = 0
        while (true) {
            val b = input.read()
            if (b < 0) return
            last4 = (last4 shl 8) or b
            if (last4 == 0x0D0A0D0A) return
        }
    }

    private fun OutputStream.head(length: Int) {
        write("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: $length\r\n\r\n".encodeToByteArray())
        flush()
    }

    private fun OutputStream.send(text: String) {
        write(text.encodeToByteArray())
        flush()
    }

    private fun hold() { released.await(30, TimeUnit.SECONDS) }

    /** A client whose hop 1 answers a redirect to [origin], and whose storage hop is the SDK's own (CIO). */
    private fun client(origin: String): FizzyClient = FizzyClient(
        authStrategy = BearerAuth(StaticTokenProvider("t")),
        config = FizzyConfig(baseUrl = base, userAgent = "test/1.0"),
        hooks = NoopHooks,
        engine = MockEngine { respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "$origin/SIGNEDPATH/file.txt?sig=SECRET")) },
        externalHttpClient = null,
    ).also { it.storageBounds = StorageBounds(stall = stall) }

    private fun assertRendersNoTarget(e: FizzyException) {
        val text = listOf(e.message, e.hint, e.toString(), e.cause?.toString()).joinToString(" | ")
        assertFalse("SIGNEDPATH" in text || "SECRET" in text, text)
    }

    @Test
    fun aPauseBetweenReadsIsNotCountedAndAStallInAReadIs() = runBlocking {
        val more = CountDownLatch(1)
        val origin = server { out ->
            out.head(100)
            out.send("abcd")
            more.await(30, TimeUnit.SECONDS)
            out.send("efgh")
            hold()
        }
        val result = client(origin).forAccount("999").uploads.download("/999/files/file.txt")
        assertEquals(100L, result.contentLength)
        val buffer = ByteArray(64)
        var got = ""
        while (got.length < 4) got += result.body.read(buffer).let { buffer.decodeToString(0, it) }
        assertEquals("abcd", got)

        // The caller's own pause, three times the bound: not counted.
        delay(stall * 3)
        more.countDown()
        got = ""
        while (got.length < 4) got += result.body.read(buffer).let { buffer.decodeToString(0, it) }
        assertEquals("efgh", got)

        // Now a read that never gets a byte: a stall, from the read.
        val started = TimeSource.Monotonic.markNow()
        val e = assertFailsWith<FizzyException.Network> { result.body.read(buffer) }
        assertTrue(started.elapsedNow() >= stall * 0.9, "fired after ${started.elapsedNow()}")
        assertTrue(e.retryable)
        assertTrue("reading the file from the storage service" in (e.hint ?: ""), e.hint)
        assertTrue(origin in (e.hint ?: ""), e.hint)
        assertRendersNoTarget(e)
        // Every later read fails the same way.
        assertEquals(e, assertFailsWith<FizzyException.Network> { result.body.read(buffer) })
    }

    @Test
    fun aStorageServiceThatNeverAnswersStallsTheCall() = runBlocking {
        val origin = server { hold() }
        val started = TimeSource.Monotonic.markNow()
        val e = assertFailsWith<FizzyException.Network> { client(origin).forAccount("999").uploads.download("/999/files/file.txt") }
        val took = started.elapsedNow()
        assertTrue(took >= stall * 0.9 && took < stall * 10, "fired after $took")
        assertTrue(e.retryable)
        assertTrue("waiting for the storage service to answer" in (e.hint ?: ""), e.hint)
        assertRendersNoTarget(e)
    }

    @Test
    fun aSlowButMovingBodyIsNeverBoundedAsAWhole() = runBlocking {
        val chunks = 8
        val origin = server { out ->
            out.head(chunks)
            repeat(chunks) {
                out.send("x")
                Thread.sleep(stall.inWholeMilliseconds / 2)
            }
        }
        val started = TimeSource.Monotonic.markNow()
        val result = client(origin).forAccount("999").uploads.download("/999/files/file.txt")
        assertEquals("x".repeat(chunks), result.body.readBytes().decodeToString())
        assertTrue(started.elapsedNow() > stall * 2, "the whole transfer outlasted the bound")
    }

    @Test
    fun cancelledMidBody(): Unit = runBlocking {
        val origin = server { out ->
            out.head(100)
            out.send("abcd")
            hold()
        }
        val result = client(origin).forAccount("999").uploads.download("/999/files/file.txt")
        val firstBytes = CompletableDeferred<Unit>()
        val outcome = CompletableDeferred<Throwable?>()
        val reader = launch(Dispatchers.Default) {
            val buffer = ByteArray(64)
            try {
                while (true) {
                    if (result.body.read(buffer) < 0) break
                    firstBytes.complete(Unit)
                }
                outcome.complete(null)
            } catch (e: Throwable) {
                outcome.complete(e)
                throw e
            }
        }
        firstBytes.await()
        withTimeout(stall / 2) { reader.cancelAndJoinQuietly() }
        assertIs<CancellationException>(outcome.await(), "the caller's cancellation is not a network error")
        result.close()
        assertFailsWith<FizzyException.Usage> { result.body.read(ByteArray(4)) }
    }

    private suspend fun kotlinx.coroutines.Job.cancelAndJoinQuietly() {
        cancel()
        join()
    }
}
