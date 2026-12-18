package com.basecamp.fizzy.auth

import com.basecamp.fizzy.AuthStrategy
import com.basecamp.fizzy.ExecutorRequest
import com.basecamp.fizzy.ExecutorResponse
import com.basecamp.fizzy.FizzyClient
import com.basecamp.fizzy.FizzyConfig
import com.basecamp.fizzy.FizzyException
import com.basecamp.fizzy.RequestExecutor
import com.basecamp.fizzy.RequestOptions
import com.basecamp.fizzy.generated.services.CompleteSignupBody
import com.basecamp.fizzy.generated.services.CreateSessionBody
import com.basecamp.fizzy.generated.services.RedeemMagicLinkBody
import com.basecamp.fizzy.generated.sessions
import com.basecamp.fizzy.refusingUnsendableValue
import io.ktor.client.engine.*
import io.ktor.client.request.*
import io.ktor.http.*
import kotlin.concurrent.atomics.AtomicReference
import kotlin.concurrent.atomics.ExperimentalAtomicApi

/**
 * Passwordless sign-in with a magic link, on the generated Sessions operations.
 *
 * 1. [requestMagicLink] starts a sign-in (`POST /session.json`). Fizzy emails a code and
 *    answers a pending authentication token, which this flow keeps.
 * 2. [redeemMagicLink] trades the code from the email for a session token
 *    (`POST /session/magic_link.json`). Fizzy reads the pending sign-in from the
 *    `pending_authentication_token` cookie, so the flow sends it as one.
 * 3. [completeSignup] names a new user when the session says signup is incomplete.
 *
 * A sign-in that finishes in another process resumes from [pendingToken], passed back as
 * `pendingToken` when building the flow or with [resume].
 *
 * ```kotlin
 * val flow = MagicLinkFlow(baseUrl = "https://app.fizzy.do")
 * flow.requestMagicLink("user@example.com")
 * val session = flow.redeemMagicLink(codeFromEmail)
 * if (session.requiresSignupCompletion) flow.completeSignup(session.sessionToken, "Ada Lovelace")
 * val client = FizzyClient { auth(CookieAuth(session.sessionToken)) }
 * ```
 *
 * The flow is pre-authentication bootstrap and carries no ambient auth. Without
 * an executor it builds its own clients, whose only credential is the flow's
 * cookie. With an [executor], every call the flow makes goes through it, as any
 * operation does, marked [ExecutorRequest.skipAuth]: a [com.basecamp.fizzy.DefaultExecutor]
 * the app delegates to runs no auth strategy for it, and an app executor that
 * authenticates should send no session credentials of its own. The flow's own
 * cookie (none on requestMagicLink, the pending token on redeem, the session on
 * completeSignup) rides in the [ExecutorRequest]'s headers: it is the flow's
 * state, which the app's executor cannot know.
 *
 * Like a client, the flow requires an HTTPS base URL except on localhost and on
 * the hosts named in [developmentHttpHosts].
 */
@OptIn(ExperimentalAtomicApi::class)
class MagicLinkFlow(
    private val baseUrl: String = FizzyConfig.DEFAULT_BASE_URL,
    private val engine: HttpClientEngine? = null,
    pendingToken: String? = null,
    /** The app's request executor for the flow's calls, or null for the SDK's own stack (with [engine]). */
    private val executor: RequestExecutor? = null,
    /**
     * Hosts the flow may reach over plain http, as [com.basecamp.fizzy.FizzyClientBuilder.developmentHttpHosts]
     * lets a client: for a CLI signing in to a development Fizzy on a LAN or
     * self-hosted name (`baseUrl = "http://fizzy.10.0.1.1.nip.io:3006"` with
     * `setOf("fizzy.10.0.1.1.nip.io")`). Set it only in debug builds. Exact,
     * case-insensitive host match on any port; an HTTPS exemption only, never a
     * same-origin one. A malformed entry fails construction with an
     * IllegalArgumentException, as an http base URL that is neither localhost
     * nor listed does.
     */
    developmentHttpHosts: Set<String> = emptySet(),
) {
    /** The flow's own copy, so a set the caller changes later can't change a later step's client. */
    private val developmentHttpHosts: Set<String> = developmentHttpHosts.toSet()

    private val pending = AtomicReference(pendingToken?.takeIf { it.isNotBlank() })

    /** The pending authentication token of the sign-in under way, or null before one starts. */
    val pendingToken: String? get() = pending.load()

    /** Starts a sign-in with no cookie: there is no sign-in yet for one to carry. */
    private val client: FizzyClient = client { }

    private fun client(cookie: String? = null, auth: AuthStrategy): FizzyClient = FizzyClient {
        baseUrl = this@MagicLinkFlow.baseUrl
        developmentHttpHosts = this@MagicLinkFlow.developmentHttpHosts
        val appExecutor = this@MagicLinkFlow.executor
        if (appExecutor != null) {
            // An engine given beside an executor is passed on, for the builder to refuse.
            this@MagicLinkFlow.engine?.let { engine = it }
            executor = FlowExecutor(appExecutor, cookie)
        } else {
            engine = this@MagicLinkFlow.engine
            auth(auth)
        }
    }

    /**
     * Hands the app's executor each request marked [ExecutorRequest.skipAuth],
     * with the flow's [cookie], when it has one, in its headers. A sign-in is
     * pre-authentication: the client's own auth must not ride on it, so a
     * [com.basecamp.fizzy.DefaultExecutor] the app delegates to runs no auth
     * strategy and sends this cookie alone. A caller Cookie is refused before
     * any request, so none is replaced.
     */
    private class FlowExecutor(private val app: RequestExecutor, private val cookie: String?) : RequestExecutor {
        override suspend fun execute(request: ExecutorRequest): ExecutorResponse = app.execute(
            ExecutorRequest(
                operation = request.operation,
                method = request.method,
                url = request.url,
                headers = if (cookie == null) {
                    request.headers
                } else {
                    // A cookie Ktor cannot send is refused without its value, as a strategy's is.
                    var headers: Headers = Headers.Empty
                    refusingUnsendableValue {
                        headers = Headers.build {
                            appendAll(request.headers)
                            set(HttpHeaders.Cookie, cookie)
                        }
                    }
                    headers
                },
                body = request.body,
                idempotent = request.idempotent,
                requestOptions = request.requestOptions,
                retryPolicy = request.retryPolicy,
                skipAuth = true,
            ),
        )

        override val supportsUploadProgress: Boolean get() = app.supportsUploadProgress
    }

    /**
     * Result of starting a sign-in.
     *
     * @property pendingAuthenticationToken The token [redeemMagicLink] sends back as a cookie.
     */
    data class MagicLinkRequest(
        val pendingAuthenticationToken: String,
    ) {
        /** Renders the token as [REDACTED], as a generated bearer member does (basecamp-sdk SPEC.md §9). */
        override fun toString(): String =
            "MagicLinkRequest(pendingAuthenticationToken=${if (pendingAuthenticationToken.isEmpty()) pendingAuthenticationToken else "[REDACTED]"})"
    }

    /**
     * Result of redeeming a magic-link code.
     *
     * @property sessionToken Session token for [CookieAuth].
     * @property requiresSignupCompletion Whether the user must still [completeSignup].
     */
    data class MagicLinkSession(
        val sessionToken: String,
        val requiresSignupCompletion: Boolean,
    ) {
        /** Renders the token as [REDACTED], as a generated bearer member does (basecamp-sdk SPEC.md §9). */
        override fun toString(): String =
            "MagicLinkSession(sessionToken=${if (sessionToken.isEmpty()) sessionToken else "[REDACTED]"}, " +
                "requiresSignupCompletion=$requiresSignupCompletion)"
    }

    /**
     * Starts a sign-in: Fizzy emails [emailAddress] a code and answers the pending token,
     * which this flow keeps for [redeemMagicLink]. Fizzy answers the same for an address it
     * does not know, so the answer says nothing about whether the account exists.
     *
     * @param requestOptions Per-call options for the CreateSession call this makes.
     */
    suspend fun requestMagicLink(emailAddress: String, requestOptions: RequestOptions = RequestOptions.Default): MagicLinkRequest {
        val pending = client.forAccount(ROOT).sessions.create(CreateSessionBody(emailAddress = emailAddress), requestOptions)
        this.pending.store(pending.pendingAuthenticationToken)
        return MagicLinkRequest(pendingAuthenticationToken = pending.pendingAuthenticationToken)
    }

    /** Resumes a sign-in another process started, from its [pendingToken]. */
    fun resume(pendingToken: String) {
        require(pendingToken.isNotBlank()) { "Pending token must not be blank" }
        pending.store(pendingToken)
    }

    /**
     * Redeems the [code] from the magic-link email for a session.
     *
     * @throws FizzyException.Usage when no sign-in is pending: call [requestMagicLink] or [resume] first.
     * @throws FizzyException.Auth when Fizzy refuses the code or the pending sign-in.
     * @param requestOptions Per-call options for the RedeemMagicLink call this makes. A
     *   caller `Cookie` is refused as for any call: the flow sends the pending cookie itself.
     */
    suspend fun redeemMagicLink(code: String, requestOptions: RequestOptions = RequestOptions.Default): MagicLinkSession {
        val redeeming = pending.load()
            ?: throw FizzyException.Usage(
                "No sign-in is pending",
                hint = "Call requestMagicLink first, or resume with the pending token",
            )
        // The cookie is bound to the token read here, so a sign-in that starts or resumes while
        // this one is under way cannot pair this code with another's pending token.
        val pendingCookie = cookie(PENDING_COOKIE, redeeming)
        val redeemer = client(pendingCookie) { request -> request.header(HttpHeaders.Cookie, pendingCookie) }
        val session = try {
            redeemer.forAccount(ROOT).sessions.redeemMagicLink(RedeemMagicLinkBody(code = code), requestOptions)
        } finally {
            redeemer.close()
        }
        // The sign-in redeemed is consumed; one a requestMagicLink started meanwhile is not.
        pending.compareAndSet(redeeming, null)
        return MagicLinkSession(
            sessionToken = session.sessionToken,
            requiresSignupCompletion = session.requiresSignupCompletion,
        )
    }

    /**
     * Completes signup for a new user, signed in with the [sessionToken] [redeemMagicLink] answered.
     *
     * @param fullName The user's full name.
     * @param requestOptions Per-call options for the CompleteSignup call this makes.
     */
    suspend fun completeSignup(sessionToken: String, fullName: String, requestOptions: RequestOptions = RequestOptions.Default) {
        val signedIn = client(cookie(SESSION_COOKIE, sessionToken), CookieAuth(sessionToken))
        try {
            signedIn.forAccount(ROOT).sessions.completeSignup(CompleteSignupBody(fullName = fullName), requestOptions)
        } finally {
            signedIn.close()
        }
    }

    /** Releases the flow's HTTP client. */
    fun close() {
        client.close()
    }

    internal companion object {
        const val PENDING_COOKIE = "pending_authentication_token"
        const val SESSION_COOKIE = "session_token"

        /**
         * Sessions are root-scoped: the generated operations ignore the account, so any id
         * reaches them.
         */
        const val ROOT = "0"

        /**
         * A cookie pair whose value is percent-encoded, so no character of a token can end it:
         * everything but ASCII letters, digits and `-._~`, as UTF-8 bytes, the set Rust's
         * `cookie_header` escapes.
         */
        fun cookie(name: String, value: String): String = "$name=${value.encodeURLParameter()}"
    }
}
