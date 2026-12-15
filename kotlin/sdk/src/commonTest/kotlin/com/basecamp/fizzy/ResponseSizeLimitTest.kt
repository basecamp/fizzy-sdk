package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.writeFully
import io.ktor.utils.io.writer
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.test.runTest
import kotlin.concurrent.Volatile
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * Response bodies are read within Go's limits: a success body past 50 MB is
 * refused (up front when its Content-Length says so, otherwise as soon as the
 * read passes the limit), and an error body is read to its first 1 MB only,
 * still mapped by its status. The sizes are written out here rather than read
 * from the SDK, so the tests say what the limits are.
 */
class ResponseSizeLimitTest {

    private val base = "https://fizzy.do"
    private val successLimit = 50L * 1024 * 1024
    private val errorLimit = 1L * 1024 * 1024

    /** How far past the limit a reader may have pulled before it stopped: the channel's buffering. */
    private val slack = 4L * 1024 * 1024

    /**
     * A body of [total] bytes, [prefix] first and spaces after, produced as it
     * is read; [produced] counts what the reader pulled (give or take the
     * channel's buffer).
     */
    private class Generated(val total: Long, val prefix: ByteArray = ByteArray(0)) {
        @Volatile
        var produced = 0L

        @OptIn(DelicateCoroutinesApi::class)
        fun channel(): ByteReadChannel = GlobalScope.writer(Dispatchers.Default) {
            try {
                channel.writeFully(prefix)
                produced += prefix.size
                val chunk = ByteArray(64 * 1024) { ' '.code.toByte() }
                while (produced < total) {
                    val n = minOf(chunk.size.toLong(), total - produced).toInt()
                    channel.writeFully(chunk, 0, n)
                    channel.flush()
                    produced += n
                }
            } catch (_: Throwable) {
                // The reader stopped and cancelled the body: what it is meant to do.
            }
        }.channel
    }

    private fun engine(
        body: Generated,
        status: HttpStatusCode = HttpStatusCode.OK,
        declaredLength: Long? = null,
        sent: MutableList<HttpRequestData> = mutableListOf(),
    ) = MockEngine { request ->
        sent += request
        val headers = buildList {
            add(HttpHeaders.ContentType to listOf("application/json"))
            declaredLength?.let { add(HttpHeaders.ContentLength to listOf(it.toString())) }
        }
        respond(body.channel(), status, headersOf(*headers.toTypedArray()))
    }

    private fun listBoards() = ExecutorRequest(
        OperationInfo(service = "Boards", operation = "ListBoards", resourceType = "board", isMutation = false),
        HttpMethod.Get, "$base/999/boards.json", Headers.Empty, null, true, RequestOptions.Default,
    )

    private inline fun <T> FizzyClient.closing(block: (FizzyClient) -> T): T = try {
        block(this)
    } finally {
        close()
    }

    // -- Success bodies --

    @Test
    fun aSuccessBodyPastTheLimitIsRefusedOnceTheReadPassesIt() = runTest {
        val body = Generated(successLimit + 8 * 1024 * 1024)
        val sent = mutableListOf<HttpRequestData>()
        val e = DefaultExecutor { accessToken("t"); baseUrl = base; engine = engine(body, sent = sent) }.use {
            assertFailsWith<FizzyException.Api> { it.execute(listBoards()) }
        }
        assertEquals(FizzyException.CODE_API, e.code)
        assertFalse(e.retryable)
        assertTrue(e.message.orEmpty().contains("$successLimit"), e.message)
        assertEquals(1, sent.size, "an oversized body was resent")
        assertTrue(body.produced <= successLimit + slack, "read ${body.produced} bytes past a $successLimit limit")
    }

    @Test
    fun aDeclaredLengthPastTheLimitIsRefusedBeforeReading() = runTest {
        val body = Generated(successLimit + 1)
        val e = DefaultExecutor { accessToken("t"); baseUrl = base; engine = engine(body, declaredLength = successLimit + 1) }.use {
            assertFailsWith<FizzyException.Api> { it.execute(listBoards()) }
        }
        assertTrue(e.message.orEmpty().contains("$successLimit"), e.message)
        assertTrue(body.produced <= slack, "read ${body.produced} bytes of a body refused by its Content-Length")
    }

    @Test
    fun aSuccessBodyExactlyAtTheLimitReadsWhole() = runTest {
        val body = Generated(successLimit)
        val response = DefaultExecutor { accessToken("t"); baseUrl = base; engine = engine(body, declaredLength = successLimit) }.use {
            it.execute(listBoards())
        }
        assertEquals(200, response.status)
        assertEquals(successLimit, response.body.size.toLong())
    }

    @Test
    fun theServicePathRefusesAnOversizedSuccessBodyWithoutResending() = runTest {
        val body = Generated(successLimit + 8 * 1024 * 1024)
        val sent = mutableListOf<HttpRequestData>()
        val e = FizzyClient { accessToken("t"); baseUrl = base; engine = engine(body, sent = sent) }.closing {
            assertFailsWith<FizzyException.Api> { it.forAccount("999").boards.list() }
        }
        assertTrue(e.message.orEmpty().contains("$successLimit"), e.message)
        assertEquals(1, sent.size)
        assertTrue(body.produced <= successLimit + slack, "read ${body.produced} bytes past a $successLimit limit")
    }

    @Test
    fun anAppExecutorsSuccessBodyPastTheLimitIsRefused() = runTest {
        val oversized = ByteArray((successLimit + 1).toInt())
        val e = FizzyClient {
            baseUrl = base
            executor = RequestExecutor { ExecutorResponse(200, Headers.Empty, oversized) }
        }.closing {
            assertFailsWith<FizzyException.Api> { it.forAccount("999").boards.list() }
        }
        assertTrue(e.message.orEmpty().contains("$successLimit"), e.message)
    }

    // -- Error bodies --

    @Test
    fun anErrorBodyIsReadToItsFirstMegabyteOnly() = runTest {
        val prefix = """{"error":"gone"}""".encodeToByteArray()
        val body = Generated(8L * 1024 * 1024, prefix)
        val response = DefaultExecutor {
            accessToken("t"); baseUrl = base; engine = engine(body, HttpStatusCode.NotFound)
        }.use { it.execute(listBoards()) }
        assertEquals(404, response.status)
        assertEquals(errorLimit, response.body.size.toLong())
        assertContentEquals(prefix, response.body.copyOf(prefix.size))
        assertTrue(body.produced <= errorLimit + slack, "read ${body.produced} bytes of an error body")
    }

    @Test
    fun anOversizedErrorBodyStillMapsToItsStatusFromItsPrefix() = runTest {
        val body = Generated(8L * 1024 * 1024, """{"error":"gone"}""".encodeToByteArray())
        val e = FizzyClient {
            accessToken("t"); baseUrl = base; engine = engine(body, HttpStatusCode.NotFound, declaredLength = 8L * 1024 * 1024)
        }.closing {
            assertFailsWith<FizzyException.NotFound> { it.forAccount("999").boards.list() }
        }
        assertEquals("gone", e.message)
        assertTrue(body.produced <= errorLimit + slack, "read ${body.produced} bytes of an error body")
    }
}
