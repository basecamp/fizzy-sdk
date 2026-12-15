package com.basecamp.fizzy.auth

import com.basecamp.fizzy.AuthStrategy
import io.ktor.client.request.*

/**
 * Cookie-based authentication strategy for Fizzy.
 *
 * Uses a session token in the `Cookie` header. This is the authentication
 * method used by the Fizzy web and mobile apps. The token is sent
 * percent-encoded, everything but ASCII letters, digits and `-._~` escaped (as
 * the magic-link flow's pending cookie and the Rust SDK send theirs), so no
 * character of it can end the cookie and start another; Rack decodes it back.
 *
 * ```kotlin
 * val client = FizzyClient {
 *     auth(CookieAuth("session_token_here"))
 * }
 * ```
 */
class CookieAuth(private val sessionToken: String) : AuthStrategy {
    init {
        require(sessionToken.isNotBlank()) { "Session token must not be blank" }
    }

    override suspend fun authenticate(request: HttpRequestBuilder) {
        request.header("Cookie", MagicLinkFlow.cookie(MagicLinkFlow.SESSION_COOKIE, sessionToken))
    }
}
