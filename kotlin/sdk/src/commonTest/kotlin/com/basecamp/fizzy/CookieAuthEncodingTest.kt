package com.basecamp.fizzy

import com.basecamp.fizzy.auth.CookieAuth
import com.basecamp.fizzy.auth.MagicLinkFlow
import com.basecamp.fizzy.generated.boards
import io.ktor.client.engine.mock.*
import io.ktor.client.request.*
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * The session token goes on the wire percent-encoded, as Rust's `cookie_header` and the
 * pending cookie already send theirs: everything outside ASCII letters, digits and `-._~`
 * is escaped, so a `;` in a token cannot end the cookie and start another, and Rack reads
 * the value back as itself.
 */
class CookieAuthEncodingTest {
    private val base = "https://fizzy.do"
    private val json = headersOf(HttpHeaders.ContentType, "application/json")

    // The same vector Rust's auth tests pin: `;`, `=`, a space, `+`, `/`, a non-ASCII
    // letter, and the four unreserved marks that stay as they are.
    private val awkward = "ab;c=d e+/é~._-"
    private val awkwardOnTheWire = "session_token=ab%3Bc%3Dd%20e%2B%2F%C3%A9~._-"

    private suspend fun cookiesSent(token: String): List<String> {
        val seen = mutableListOf<HttpRequestData>()
        val client = FizzyClient {
            auth(CookieAuth(token))
            baseUrl = base
            engine = MockEngine { request -> seen += request; respond("[]", HttpStatusCode.OK, json) }
        }
        client.forAccount("999").boards.list()
        client.close()
        return seen.single().headers.getAll(HttpHeaders.Cookie).orEmpty()
    }

    @Test
    fun aSessionTokenIsSentPercentEncodedAsOneCookie() = runTest {
        assertEquals(listOf(awkwardOnTheWire), cookiesSent(awkward))
    }

    @Test
    fun aPlainSessionTokenGoesOutByteForByteAsBefore() = runTest {
        val plain = "eyJfcmFpbHMiOnsiZGF0YSI6MX19--0a1b2c3d4e5f_AZaz09.~"
        assertEquals(listOf("session_token=$plain"), cookiesSent(plain))
    }

    @Test
    fun aControlCharacterInASessionTokenIsEscapedNotQuoted() = runTest {
        // Encoded, nothing is left that Ktor cannot send, so it goes out escaped (as Rust
        // sends it) rather than being refused: Fizzy answers 401 for a token it never issued.
        assertEquals(listOf("session_token=x%0D%0Ay"), cookiesSent("x\r\ny"))
    }

    @Test
    fun completeSignupSendsTheSessionTokenPercentEncoded() = runTest {
        val seen = mutableListOf<HttpRequestData>()
        val engine = MockEngine { request -> seen += request; respond("", HttpStatusCode.Created, json) }
        val flow = MagicLinkFlow(baseUrl = base, engine = engine)
        flow.completeSignup(awkward, "Ada Lovelace")
        flow.close()
        assertEquals(listOf(awkwardOnTheWire), seen.single().headers.getAll(HttpHeaders.Cookie))
    }
}
