package com.basecamp.fizzy

import com.basecamp.fizzy.auth.CookieAuth
import com.basecamp.fizzy.auth.MagicLinkFlow
import com.basecamp.fizzy.generated.boards
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.encodedPath
import io.ktor.http.headersOf
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull

/**
 * MagicLinkFlow is pre-authentication bootstrap: through an app executor that
 * delegates to a [DefaultExecutor] configured with the app's own auth, the
 * flow's requests carry none of it. The only credential on the wire is the
 * flow's own cookie. Asserted on what the default stack's engine was sent.
 */
class MagicLinkFlowAmbientAuthTest {
    private val base = "https://fizzy.do"
    private val json = headersOf(HttpHeaders.ContentType, "application/json")
    private val ambientSecret = "AMBIENT-SESSION-SECRET"

    /** The two ambient strategies an app's default executor may carry. */
    private val strategies: List<Pair<String, FizzyClientBuilder.() -> Unit>> = listOf(
        "cookie session" to { auth(CookieAuth(ambientSecret)) },
        "bearer token" to { accessToken(ambientSecret) },
    )

    private class Wire(val sent: MutableList<HttpRequestData> = mutableListOf())

    /** The app's default executor over a recording engine, and an app wrapper that delegates to it unchanged. */
    private fun appExecutor(strategy: FizzyClientBuilder.() -> Unit, wire: Wire): Pair<DefaultExecutor, RequestExecutor> {
        val inner = DefaultExecutor {
            strategy()
            baseUrl = base
            engine = MockEngine { request ->
                wire.sent += request
                when (request.url.encodedPath) {
                    "/session.json" -> respond("""{"pending_authentication_token":"pend/1+2="}""", HttpStatusCode.Created, json)
                    "/session/magic_link.json" -> respond("""{"session_token":"st-1","requires_signup_completion":true}""", HttpStatusCode.OK, json)
                    "/signup/completion.json" -> respond("", HttpStatusCode.Created)
                    else -> respond("[]", HttpStatusCode.OK, json)
                }
            }
        }
        return inner to RequestExecutor { request -> inner.execute(request) }
    }

    private fun assertNoAmbient(request: HttpRequestData, label: String) {
        assertNull(request.headers[HttpHeaders.Authorization], "$label: no Authorization")
        request.headers.entries().forEach { (name, values) ->
            assertFalse(values.any { ambientSecret in it }, "$label: the ambient credential rode in $name")
        }
    }

    @Test
    fun aFreshFlowStartsBareAndRedeemsWithExactlyThePendingCookie() = runTest {
        for ((name, strategy) in strategies) {
            val wire = Wire()
            val (inner, app) = appExecutor(strategy, wire)
            val flow = MagicLinkFlow(baseUrl = base, executor = app)

            flow.requestMagicLink("ada@example.com")
            val session = flow.redeemMagicLink("ABC123")
            assertEquals("st-1", session.sessionToken, name)

            assertEquals(listOf("/session.json", "/session/magic_link.json"), wire.sent.map { it.url.encodedPath }, name)
            val (start, redeem) = wire.sent
            assertNull(start.headers.getAll(HttpHeaders.Cookie), "$name: start carries no Cookie")
            assertNoAmbient(start, "$name: start")
            assertEquals(listOf("pending_authentication_token=pend%2F1%2B2%3D"), redeem.headers.getAll(HttpHeaders.Cookie), name)
            assertNoAmbient(redeem, "$name: redeem")
            flow.close()
            inner.close()
        }
    }

    @Test
    fun aResumedFlowRedeemsWithExactlyItsPendingCookie() = runTest {
        for ((name, strategy) in strategies) {
            val wire = Wire()
            val (inner, app) = appExecutor(strategy, wire)
            val built = MagicLinkFlow(baseUrl = base, executor = app, pendingToken = "pend-9")
            built.redeemMagicLink("XYZ")
            val resumed = MagicLinkFlow(baseUrl = base, executor = app)
            resumed.resume("pend-10")
            resumed.redeemMagicLink("XYZ")

            assertEquals(
                listOf(listOf("pending_authentication_token=pend-9"), listOf("pending_authentication_token=pend-10")),
                wire.sent.map { it.headers.getAll(HttpHeaders.Cookie) },
                name,
            )
            wire.sent.forEach { assertNoAmbient(it, "$name: resumed redeem") }
            built.close()
            resumed.close()
            inner.close()
        }
    }

    @Test
    fun signupCompletionCarriesExactlyTheFlowsSessionCookie() = runTest {
        for ((name, strategy) in strategies) {
            val wire = Wire()
            val (inner, app) = appExecutor(strategy, wire)
            val flow = MagicLinkFlow(baseUrl = base, executor = app)
            flow.completeSignup("st-1", "Ada Lovelace")

            val request = wire.sent.single()
            assertEquals("/signup/completion.json", request.url.encodedPath, name)
            assertEquals(listOf("session_token=st-1"), request.headers.getAll(HttpHeaders.Cookie), name)
            assertNoAmbient(request, "$name: completeSignup")
            flow.close()
            inner.close()
        }
    }

    @Test
    fun anOrdinaryGeneratedCallThroughTheSameExecutorStillCarriesTheStrategysCredential() = runTest {
        val expected = mapOf(
            "cookie session" to (HttpHeaders.Cookie to "session_token=$ambientSecret"),
            "bearer token" to (HttpHeaders.Authorization to "Bearer $ambientSecret"),
        )
        for ((name, strategy) in strategies) {
            val wire = Wire()
            val (inner, app) = appExecutor(strategy, wire)
            val client = FizzyClient { baseUrl = base; executor = app }
            client.forAccount("12345").boards.list()

            val (header, value) = expected.getValue(name)
            assertEquals(listOf(value), wire.sent.single().headers.getAll(header), name)
            client.close()
            inner.close()
        }
    }

    @Test
    fun aSkipAuthRequestCarriesNoStrategyCredentialOnAnyAttemptOrHop() = runTest {
        for ((name, strategy) in strategies) {
            val sent = mutableListOf<HttpRequestData>()
            val inner = DefaultExecutor {
                strategy()
                baseUrl = base
                engine = MockEngine { request ->
                    sent += request
                    when (sent.size) {
                        1 -> respond("", HttpStatusCode.ServiceUnavailable, json)
                        2 -> respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "$base/12345/boards/all.json"))
                        else -> respond("[]", HttpStatusCode.OK, json)
                    }
                }
            }
            val request = ExecutorRequest(
                OperationInfo(service = "Boards", operation = "ListBoards", resourceType = "board", isMutation = false),
                HttpMethod.Get, "$base/12345/boards.json",
                headersOf(HttpHeaders.Cookie, "pending_authentication_token=p"),
                null, true, RequestOptions.Default,
                RetryPolicy(3, setOf(503), 1, RetryPolicy.Backoff.Constant),
                skipAuth = true,
            )
            assertEquals(200, inner.execute(request).status, name)
            assertEquals(3, sent.size, "$name: a retry and a redirect hop")
            sent.forEachIndexed { i, r ->
                val label = "$name: attempt " + (i + 1)
                assertEquals(listOf("pending_authentication_token=p"), r.headers.getAll(HttpHeaders.Cookie), label)
                assertNoAmbient(r, label)
            }
            inner.close()
        }
    }

    // The flow's cookie is percent-encoded, as CookieAuth's is, so a control character in a
    // session token goes out escaped as one cookie: nothing is left for Ktor to refuse.
    @Test
    fun aControlCharacterInTheFlowCookieGoesOutEscaped() = runTest {
        val wire = Wire()
        val (inner, app) = appExecutor({ accessToken("t") }, wire)
        val flow = MagicLinkFlow(baseUrl = base, executor = app)
        flow.completeSignup("x\r\nLEAKED", "Ada")
        assertEquals(listOf("session_token=x%0D%0ALEAKED"), wire.sent.single().headers.getAll(HttpHeaders.Cookie))
        assertNoAmbient(wire.sent.single(), "signup")
        flow.close()
        inner.close()
    }
}
