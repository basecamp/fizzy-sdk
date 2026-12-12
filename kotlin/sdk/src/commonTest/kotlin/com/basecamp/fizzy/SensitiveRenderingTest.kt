package com.basecamp.fizzy

import com.basecamp.fizzy.auth.MagicLinkFlow
import com.basecamp.fizzy.generated.devices
import com.basecamp.fizzy.generated.models.AccessToken
import com.basecamp.fizzy.generated.models.AccessTokenPermission
import com.basecamp.fizzy.generated.models.PendingAuthentication
import com.basecamp.fizzy.generated.models.SessionAuthorization
import com.basecamp.fizzy.generated.models.Webhook
import com.basecamp.fizzy.generated.services.CreatePushSubscriptionBody
import com.basecamp.fizzy.generated.services.RedeemMagicLinkBody
import com.basecamp.fizzy.generated.services.RegisterDeviceBody
import com.basecamp.fizzy.generated.sessions
import com.basecamp.fizzy.generated.webhooks
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.time.Instant

/**
 * basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted" (ported from
 * basecamp-sdk#1234): a member whose x-fizzy-sensitive says bearer renders as
 * [REDACTED] in toString, however the value is reached, and keeps its value
 * everywhere else. Each value here is a canary no rendering may carry.
 */
class SensitiveRenderingTest {

    private val pushToken = "apns-canary-7f3a-push-token"
    private val sessionToken = "session-canary-91bc"
    private val pendingToken = "pending-canary-44d2"
    private val accessToken = "fizzy-canary-access-0e1f"
    private val signingSecret = "whsec-canary-5a6b"
    private val magicCode = "CANARY7"
    private val authKey = "auth-key-canary-c3d4"
    private val instant = Instant.parse("2026-12-11T00:00:00Z")

    private val webhook = Webhook(
        id = "w1", name = "Deploys", payloadUrl = "https://example.com/hook", url = "https://fizzy.do/1/webhooks/w1",
        subscribedActions = listOf("card_published"), signingSecret = signingSecret, active = true, createdAt = instant,
    )

    private fun assertRedacts(text: String, vararg secrets: String) {
        for (secret in secrets) assertFalse(secret in text, "renders $secret: $text")
        assertTrue("[REDACTED]" in text, "shows no [REDACTED]: $text")
    }

    @Test
    fun aWebhookRendersItsSigningSecretRedactedAndTheRestAsADataClassWould() {
        assertEquals(
            "Webhook(id=w1, name=Deploys, payloadUrl=https://example.com/hook, url=https://fizzy.do/1/webhooks/w1, " +
                "subscribedActions=[card_published], signingSecret=[REDACTED], active=true, createdAt=$instant, " +
                "updatedAt=null, board=null)",
            webhook.toString(),
        )
        assertRedacts("$webhook", signingSecret)
        assertRedacts(listOf(webhook).toString(), signingSecret)
        assertRedacts(mapOf("w" to webhook).toString(), signingSecret)
        assertRedacts(Pair(webhook, 1).toString(), signingSecret)
    }

    @Test
    fun theSecretKeepsItsValueOnTheWireAndInEquality() {
        assertEquals(signingSecret, webhook.signingSecret)
        assertTrue(signingSecret in Json.encodeToString(Webhook.serializer(), webhook))
        assertEquals(webhook, webhook.copy())
        assertEquals(webhook.hashCode(), webhook.copy().hashCode())
        assertFalse(webhook == webhook.copy(signingSecret = "other"))
        val decoded = Json.decodeFromString(SessionAuthorization.serializer(), """{"session_token":"$sessionToken","requires_signup_completion":false}""")
        assertEquals(sessionToken, decoded.sessionToken)
    }

    @Test
    fun everyGeneratedBearerModelRendersRedacted() {
        assertEquals(
            "SessionAuthorization(sessionToken=[REDACTED], requiresSignupCompletion=true)",
            SessionAuthorization(sessionToken = sessionToken, requiresSignupCompletion = true).toString(),
        )
        assertEquals(
            "PendingAuthentication(pendingAuthenticationToken=[REDACTED])",
            PendingAuthentication(pendingAuthenticationToken = pendingToken).toString(),
        )
        val token = AccessToken(id = "t1", description = "CI", permission = AccessTokenPermission.READ, createdAt = instant, token = accessToken)
        assertRedacts(token.toString(), accessToken)
    }

    @Test
    fun anEmptyOrAbsentValueRendersAsItself() {
        val listed = AccessToken(id = "t1", description = "CI", permission = AccessTokenPermission.READ, createdAt = instant)
        assertTrue(listed.toString().endsWith("token=null)"), listed.toString())
        assertTrue(listed.copy(token = "").toString().endsWith("token=)"), listed.toString())
        assertEquals("PendingAuthentication(pendingAuthenticationToken=)", PendingAuthentication("").toString())
    }

    @Test
    fun requestBodiesRenderTheBearerRedacted() {
        assertEquals(
            "RegisterDeviceBody(token=[REDACTED], platform=apple, name=phone)",
            RegisterDeviceBody(token = pushToken, platform = "apple", name = "phone").toString(),
        )
        assertEquals("RedeemMagicLinkBody(code=[REDACTED])", RedeemMagicLinkBody(code = magicCode).toString())
        assertEquals(
            "CreatePushSubscriptionBody(endpoint=https://push.example/x, p256dhKey=pk, authKey=[REDACTED])",
            CreatePushSubscriptionBody(endpoint = "https://push.example/x", p256dhKey = "pk", authKey = authKey).toString(),
        )
        assertEquals(RegisterDeviceBody(pushToken, "apple"), RegisterDeviceBody(pushToken, "apple").copy())
    }

    @Test
    fun theMagicLinkFlowsOwnTypesRenderTheirTokensRedacted() {
        assertEquals(
            "MagicLinkRequest(pendingAuthenticationToken=[REDACTED])",
            MagicLinkFlow.MagicLinkRequest(pendingToken).toString(),
        )
        val session = MagicLinkFlow.MagicLinkSession(sessionToken, requiresSignupCompletion = false)
        assertEquals("MagicLinkSession(sessionToken=[REDACTED], requiresSignupCompletion=false)", session.toString())
        assertEquals(sessionToken, session.sessionToken)
        assertEquals(session, session.copy())
    }

    @Test
    fun userDataIsNotBearerAndRendersAsADataClassWould() {
        // Only bearer members redact; a webhook's payload URL is not.
        assertTrue("payloadUrl=https://example.com/hook" in webhook.toString())
    }

    /** Everything the SDK hands a hook, as a hook that logs it would render it. */
    private class Recording : FizzyHooks {
        val lines = mutableListOf<String>()
        private fun chain(e: Throwable?): String =
            generateSequence(e) { it.cause }.joinToString(" <- ") { "$it ${it.message} ${(it as? FizzyException)?.hint}" }
        override fun onOperationStart(info: OperationInfo) { lines += "$info" }
        override fun onOperationEnd(info: OperationInfo, result: OperationResult) { lines += "$info $result ${chain(result.error)}" }
        override fun onRequestStart(info: RequestInfo) { lines += "$info" }
        override fun onRequestEnd(info: RequestInfo, result: RequestResult) { lines += "$info $result" }
        override fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) { lines += "$info $attempt ${chain(error)}" }
    }

    private fun client(hooks: FizzyHooks, status: Int, body: String) = FizzyClient {
        accessToken("t")
        enableRetry = false
        this.hooks = hooks
        engine = MockEngine { respond(body, HttpStatusCode.fromValue(status), headersOf(HttpHeaders.ContentType, "application/json")) }
    }

    @Test
    fun hooksNeverCarryABearerValueOnSuccessOrFailure() = runTest {
        // Success: the push token goes out in the request body.
        val registered = Recording()
        client(registered, 204, "").forAccount("1").devices.register(RegisterDeviceBody(token = pushToken, platform = "apple"))
        // Failure: a 422 whose body echoes the token back.
        val rejected = Recording()
        val failure = runCatching {
            client(rejected, 422, """{"error":"Validation failed","device":{"token":"$pushToken"}}""")
                .forAccount("1").devices.register(RegisterDeviceBody(token = pushToken, platform = "apple"))
        }.exceptionOrNull()
        assertEquals(422, (failure as? FizzyException)?.httpStatus, "$failure")
        // The caller's error renders without it too; its body is kept, as the caller's data.
        assertFalse(pushToken in "$failure ${failure?.message}", "$failure")
        assertTrue(pushToken in (failure as FizzyException.Validation).body!!)
        // A sign-in: the code goes out, the session token comes back.
        val signedIn = Recording()
        client(signedIn, 200, """{"session_token":"$sessionToken","requires_signup_completion":false}""")
            .forAccount("1").sessions.redeemMagicLink(RedeemMagicLinkBody(code = magicCode))
        // A webhook read: the signing secret comes back.
        val read = Recording()
        client(read, 200, Json.encodeToString(Webhook.serializer(), webhook)).forAccount("1").webhooks.get("b1", "w1")

        for ((name, hooks) in listOf("register" to registered, "422" to rejected, "sign-in" to signedIn, "webhook" to read)) {
            assertTrue(hooks.lines.isNotEmpty(), "$name: no hook fired")
            for (line in hooks.lines) {
                for (canary in listOf(pushToken, sessionToken, magicCode, signingSecret)) {
                    assertFalse(canary in line, "$name: a hook carries $canary: $line")
                }
            }
        }
    }
}
