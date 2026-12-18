package com.basecamp.fizzy

import com.basecamp.fizzy.generated.devices
import io.ktor.client.engine.mock.*
import io.ktor.client.plugins.*
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import java.io.ByteArrayOutputStream
import java.io.PrintStream
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * consoleHooks() prints what it is given to stdout, retries on by default. A path
 * carries values that are not the SDK's to print: UnregisterDevice
 * (`DELETE /{accountId}/devices/{deviceToken}`) puts a push token in it. Every line
 * keeps the origin and the route's literal segments, and prints `*` for any other
 * segment; no query or fragment.
 */
class ConsoleHooksProjectionTest {
    private val deviceToken = "fcm-TOKEN_abc:123"
    private val marker = "TOKEN_abc"

    private inline fun captured(block: () -> Unit): String {
        val previous = System.out
        val buffer = ByteArrayOutputStream()
        System.setOut(PrintStream(buffer, true, "UTF-8"))
        try {
            block()
        } finally {
            System.out.flush()
            System.setOut(previous)
        }
        return buffer.toString("UTF-8")
    }

    private fun assertNoToken(out: String) {
        assertFalse(out.contains(marker), "the device token was printed:\n$out")
        assertFalse(out.contains("999"), "the account id was printed:\n$out")
    }

    @Test
    fun aRetriedUnregisterPrintsTheRouteNotTheDeviceToken() = runTest {
        var calls = 0
        val client = FizzyClient {
            accessToken("t")
            baseUrl = "https://fizzy.do"
            hooks = consoleHooks(logOperations = true, logRequests = true, logRetries = true)
            engine = MockEngine {
                calls++
                if (calls < 3) respond("", HttpStatusCode.ServiceUnavailable) else respond("", HttpStatusCode.NoContent)
            }
        }
        val out = captured { client.forAccount("999").devices.unregister(deviceToken) }
        client.close()

        assertEquals(3, calls)
        assertTrue(out.contains("Retrying DELETE https://fizzy.do/*/devices/*"), out)
        assertTrue(out.contains("-> DELETE https://fizzy.do/*/devices/*"), out)
        assertTrue(out.contains("<- DELETE https://fizzy.do/*/devices/* 204"), out)
        assertNoToken(out)
    }

    @Test
    fun aFailedUnregisterPrintsNoDeviceTokenInItsError() = runTest {
        val client = FizzyClient {
            accessToken("t")
            baseUrl = "https://fizzy.do"
            hooks = consoleHooks(logOperations = true, logRequests = true, logRetries = true)
            engine = MockEngine { request -> throw HttpRequestTimeoutException(request) }
        }
        val out = captured {
            assertFailsWith<FizzyException> { client.forAccount("999").devices.unregister(deviceToken) }
        }
        client.close()

        assertTrue(out.contains("UnregisterDevice failed"), out)
        assertNoToken(out)
    }

    @Test
    fun noQueryFragmentOrUnknownSegmentIsPrinted() {
        val hooks = consoleHooks(logOperations = true, logRequests = true, logRetries = true)
        val url = "https://fizzy.do/999/boards/x7.json?page=2&cursor=QUERYMARK#FRAGMARK"
        val info = RequestInfo(method = "GET", url = url, attempt = 2)
        val out = captured {
            hooks.onRequestStart(info)
            hooks.onRequestEnd(info, RequestResult(statusCode = 503, duration = kotlin.time.Duration.ZERO))
            hooks.onRetry(info, 2, IllegalStateException("upstream said $url"), 10)
        }

        assertTrue(out.contains("GET https://fizzy.do/*/boards/*.json"), out)
        for (secret in listOf("QUERYMARK", "FRAGMARK", "x7", "999", "page=2")) {
            assertFalse(out.contains(secret), "$secret was printed:\n$out")
        }
    }

    @Test
    fun anUnparsableUrlPrintsNoneOfItsText() {
        val out = captured {
            consoleHooks(logRequests = true).onRequestStart(RequestInfo("GET", "not a url TOKEN_abc", 1))
        }
        assertNoToken(out)
    }
}
