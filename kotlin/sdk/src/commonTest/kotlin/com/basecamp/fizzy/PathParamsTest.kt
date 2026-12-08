package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.cards
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlin.time.Duration

/**
 * Path arguments, the account ID among them, are each escaped as exactly one
 * path segment, and a value that cannot be one (empty, ".", "..") is refused
 * as a usage error before anything is sent.
 */
class PathParamsTest {

    private val origin = "https://fizzy.do"

    private fun mockClient(paths: MutableList<String>, body: String): FizzyClient {
        val engine = MockEngine { request ->
            paths += request.url.encodedPath
            respond(
                content = body,
                status = HttpStatusCode.OK,
                headers = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
            )
        }
        return FizzyClient(
            authStrategy = BearerAuth(StaticTokenProvider("test-token")),
            config = FizzyConfig(baseUrl = origin, userAgent = "test/1.0", timeout = Duration.INFINITE),
            hooks = object : FizzyHooks {},
            engine = engine,
            externalHttpClient = null,
        )
    }

    private val board = """{"id":"b1","name":"B","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"$origin/999/boards/b1"}"""

    @Test
    fun eachArgumentIsEscapedAsOneSegment() = runTest {
        val paths = mutableListOf<String>()
        mockClient(paths, board).forAccount("9/9 x").boards.get("1/closure?x#y%z w")
        assertEquals(listOf("/9%2F9%20x/boards/1%2Fclosure%3Fx%23y%25z%20w"), paths)
    }

    @Test
    fun aPageReadEscapesItsArguments() = runTest {
        val paths = mutableListOf<String>()
        mockClient(paths, "[]").forAccount("999").cards.listColumnCardsPage("b/1", "c 1?")
        assertEquals(listOf("/999/boards/b%2F1/columns/c%201%3F/cards.json"), paths)
    }

    @Test
    fun everythingButUnreservedCharactersIsEscaped() {
        assertEquals("a%21b%27c%28d%29e%2Af-g.h_i~j%C3%A9", encodePathSegment("a!b'c(d)e*f-g.h_i~j\u00e9"))
        // A surrogate pair is one character, sent as its four UTF-8 bytes.
        assertEquals("%F0%9F%99%82", escapePathParam("\uD83D\uDE42"))
    }

    @Test
    fun emptyAndDotArgumentsAreRefusedBeforeSending() = runTest {
        val paths = mutableListOf<String>()
        val account = mockClient(paths, board).forAccount("999")
        for (value in listOf("", ".", "..", "a\uD800b", "a\uDC00")) {
            val error = assertFailsWith<FizzyException.Usage> { account.boards.get(value) }
            assertTrue(error.message!!.contains("not a path parameter value"), error.message)
            assertFailsWith<FizzyException.Usage> { account.cards.listColumnCardsPage("b1", value) }
        }
        assertEquals(emptyList(), paths)
    }

    @Test
    fun emptyAndDotAccountIdsAreRefused() {
        val client = mockClient(mutableListOf(), board)
        for (value in listOf("", " ", ".", "..", "a\uD800b")) {
            assertFailsWith<IllegalArgumentException> { client.forAccount(value) }
        }
    }
}
