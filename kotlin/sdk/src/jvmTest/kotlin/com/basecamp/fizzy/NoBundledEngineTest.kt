package com.basecamp.fizzy

import com.basecamp.fizzy.auth.MagicLinkFlow
import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.http.NO_ENGINE_MESSAGE
import com.basecamp.fizzy.http.defaultEngineAvailable
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.headersOf
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * What a consumer of fizzy-sdk alone sees: no Ktor engine. The jvmTest task
 * excludes this class, and the jvmTestNoEngine task (sdk/build.gradle.kts) runs
 * it on jvmTest's classpath less ktor-client-cio.
 */
class NoBundledEngineTest {
    private val json = headersOf(HttpHeaders.ContentType, "application/json")

    @Test
    fun theClasspathCarriesNoEngine() {
        // The premise of every other test here. If an engine reaches this
        // classpath some other way, they would pass for the wrong reason.
        assertFalse(defaultEngineAvailable(), "a Ktor engine is on the no-engine test classpath")
    }

    @Test
    fun theMessageNamesEachWayOut() {
        // Held apart from the constant the tests below compare against, so a
        // generic message in its place fails here.
        for (way in listOf("com.basecamp:fizzy-sdk-cio", "ktor-client-okhttp", "engine = ...", "httpClient = ...", "MagicLinkFlow(engine = ...)")) {
            assertTrue(NO_ENGINE_MESSAGE.contains(way), "the no-engine message doesn't name ${way}: ${NO_ENGINE_MESSAGE}")
        }
    }

    @Test
    fun aClientWithoutAnEngineFailsNamingTheWayOut() {
        val e = assertFailsWith<IllegalStateException> {
            FizzyClient { accessToken("token") }
        }
        assertEquals(NO_ENGINE_MESSAGE, e.message)
    }

    // DefaultExecutor and MagicLinkFlow build their clients through the same
    // builder, so they fail the same way, as themselves, at construction.
    @Test
    fun aDefaultExecutorWithoutAnEngineFailsTheSameWay() {
        val e = assertFailsWith<IllegalStateException> {
            DefaultExecutor { accessToken("token") }
        }
        assertEquals(NO_ENGINE_MESSAGE, e.message)
    }

    @Test
    fun aMagicLinkFlowWithoutAnEngineFailsTheSameWay() {
        val e = assertFailsWith<IllegalStateException> { MagicLinkFlow() }
        assertEquals(NO_ENGINE_MESSAGE, e.message)
    }

    @Test
    fun aCallerEngineNeedsNothingOnTheClasspath() = runBlocking {
        val client = FizzyClient {
            accessToken("token")
            engine = MockEngine { respond("[]", headers = json) }
        }
        assertEquals(0, client.forAccount("12345").boards.list().size)
        client.close()
    }

    // An app executor sends every request itself; the SDK only materializes
    // its responses, which needs no engine on the classpath.
    @Test
    fun anAppExecutorNeedsNothingOnTheClasspath() = runBlocking {
        val executor = RequestExecutor { ExecutorResponse(200, json, "[]".encodeToByteArray()) }
        val client = FizzyClient { this.executor = executor }
        assertEquals(0, client.forAccount("12345").boards.list().size)
        client.close()

        val flow = MagicLinkFlow(executor = RequestExecutor {
            ExecutorResponse(201, json, """{"pending_authentication_token":"p"}""".encodeToByteArray())
        })
        assertEquals("p", flow.requestMagicLink("ada@example.com").pendingAuthenticationToken)
        flow.close()
    }
}
