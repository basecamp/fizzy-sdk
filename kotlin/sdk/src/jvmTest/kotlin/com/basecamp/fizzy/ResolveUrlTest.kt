package com.basecamp.fizzy

import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respondOk
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull

/** URL resolution beyond the shared vectors: the Kotlin surface and its types. */
class ResolveUrlTest {

    private fun account(baseUrl: String = "https://app.fizzy.do") =
        FizzyClient {
            accessToken("test")
            this.baseUrl = baseUrl
            engine = MockEngine { respondOk("") }
        }.forAccount("1234567")

    @Test fun aCardNamesItsReadAndTypedIds() {
        val r = account().resolveUrl("https://app.fizzy.do/1234567/cards/42#comment_03f5v9zo9qlcwwpyc0ascnikz")
        r as ResolvedUrl.Resource
        assertEquals(ResourceKind.Card, r.kind)
        assertEquals("GetCard", r.operation)
        assertEquals("1234567", r.accountId)
        assertEquals(listOf<ResourceParam>(ResourceParam.Integer("cardNumber", 42L)), r.params)
        // The type the generated read takes: account.cards.get(cardNumber: Long).
        val cardNumber: Long = r.integer("cardNumber")!!
        assertEquals(42L, cardNumber)
        assertNull(r.id("cardNumber"))
        assertEquals("03f5v9zo9qlcwwpyc0ascnikz", r.anchor)
    }

    @Test fun onlyTheHostKtorSendsToCountsAsLocalhost() {
        // The base URL's HTTPS waiver reads the host Ktor sends to.
        for (url in listOf("http://evil.example#.localhost", "http://evil.example?.localhost", "http://localhost@evil.example", "http://a.localhost@evil.example")) {
            assertEquals(false, isLocalhost(url), url)
            assertFailsWith<IllegalArgumentException>(url) { account(url) }
        }
        for (url in listOf("http://localhost:3006", "http://APP.FIZZY.LOCALHOST:3006", "http://127.0.0.1")) {
            assertEquals(true, isLocalhost(url), url)
        }
    }

    @Test fun theBaseOriginIsReadAsKtorSendsToIt() {
        val r = account("https://fizzy.do:000443").resolveUrl("https://app.fizzy.do/1234567/cards/42")
        assertEquals(ResourceKind.Card, (r as ResolvedUrl.Resource).kind)
    }

    @Test fun aColumnKeepsItsLabelsInOrder() {
        val board = "03f5v9zkft4hj9qq0lsn9ohcm"
        val column = "03f5v9zkft4hj9qq0lsn9ohcy"
        val r = account().resolveUrl("https://fizzy.do/0001234567/boards/$board/columns/$column.json")
        r as ResolvedUrl.Resource
        assertEquals(listOf(ResourceParam.Id("boardId", board), ResourceParam.Id("columnId", column)), r.params)
        assertNull(r.anchor)
    }

    @Test fun everyOutcomeIsAValue() {
        val a = account()
        assertEquals(ResolvedUrl.OtherAccount("7654"), a.resolveUrl("https://app.fizzy.do/0007654/cards/1"))
        assertEquals(ResolvedUrl.Unrecognized("1234567"), a.resolveUrl("https://app.fizzy.do/1234567/cards"))
        assertEquals(ResolvedUrl.Unrecognized(null), a.resolveUrl("https://app.fizzy.do/"))
        assertEquals(ResolvedUrl.Foreign, a.resolveUrl("https://app.fizzy.do.evil.example/1234567/cards/1"))
        assertEquals(ResolvedUrl.Invalid, a.resolveUrl("https://app.fizzy.do/1234567/cards/1\\x"))
        assertEquals(ResolvedUrl.Invalid, a.resolveUrl("not a url"))
    }

    @Test fun aNonAsciiSchemeLookalikeIsInvalidNotFolded() {
        // U+017F (long s) folds to 's' under a case-insensitive compare.
        assertEquals(ResolvedUrl.Invalid, account().resolveUrl("http\u017F://app.fizzy.do/1234567/cards/1"))
        assertFailsWith<FizzyException.Usage> { account().resolveUrl("x", listOf("http\u017F://staging.example")) }
    }

    @Test fun aLocalhostBaseUrlResolvesItsOwnOrigin() {
        val a = account("http://fizzy.localhost:3006")
        val r = a.resolveUrl("http://fizzy.localhost:3006/1234567/users/03f5v9zkft4hj9qq0lsn9ohcm")
        assertEquals(ResourceKind.User, (r as ResolvedUrl.Resource).kind)
        assertEquals(ResolvedUrl.Foreign, a.resolveUrl("https://app.fizzy.do/1234567/cards/1"))
    }

    @Test fun aBadOriginThrowsBeforeTheUrlIsRead() {
        val a = account()
        for (bad in listOf("https://staging.example/path", "staging.example", "http://staging.example", "https://[::1]")) {
            assertFailsWith<FizzyException.Usage>(bad) { a.resolveUrl("not a url", listOf(bad)) }
        }
    }

    @Test fun theSwitchIsExhaustiveOverTheOutcomes() {
        val label = when (val r = account().resolveUrl("https://app.fizzy.do/1234567/cards/9")) {
            is ResolvedUrl.Resource -> r.kind.name
            is ResolvedUrl.OtherAccount -> "other"
            is ResolvedUrl.Unrecognized -> "unrecognized"
            ResolvedUrl.Foreign -> "foreign"
            ResolvedUrl.Invalid -> "invalid"
        }
        assertEquals("Card", label)
    }
}
