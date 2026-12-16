package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.identity
import io.ktor.client.engine.mock.*
import io.ktor.client.request.HttpRequestData
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

/**
 * A base URL whose host Ktor would invent. Ktor's `Url` reads a missing or
 * blank host as `localhost`, so a client built on `https://:443` sent every
 * generated call, with its Authorization, to localhost. The builder refuses
 * those spellings, and the default request path holds every send to the base
 * URL's origin, so neither half alone is what keeps the credential home.
 */
class BaseUrlHostTest {
    private val json = headersOf(HttpHeaders.ContentType, "application/json")

    /** Empty or userinfo-only authorities: Ktor reads each as host localhost. */
    private val emptyHosts = listOf(
        "https://",
        "HTTPS://",
        "https:",
        "https://:",
        "https://?q",
        "https://#f",
        "https://:443",
        "https://:443/",
        "https://@",
        "https://@/x",
        "https://@:443",
        "https://user@",
        "https://u:p@:443",
        "https://localhost@",
        "https://localhost:x@",
        "https://localhost@:443",
        "http://:3000",
        "http://@",
    )

    /** Whitespace or a control character in the authority, alone or beside a real host. */
    private val blankHosts = listOf(" ", "\t", "\n", "\r", "\u000B", " ", "\u0000").flatMap { c ->
        listOf(
            "https://$c",
            "https://$c/x",
            "https://$c:443",
            "https://app.fizzy.do$c",
            "https://${c}app.fizzy.do",
            "https://app$c.fizzy.do",
            "https://app.fizzy.do:443$c",
            "http://$c",
            "http://localhost$c:3000",
        )
    }

    private fun build(baseUrl: String, engine: MockEngine) = FizzyClient {
        accessToken("SECRET-TOKEN")
        this.baseUrl = baseUrl
        this.engine = engine
        enableRetry = false
    }

    /** The default stack on [baseUrl], past the builder: what a config the builder never saw would send. */
    private fun unchecked(baseUrl: String, engine: MockEngine) = FizzyClient(
        BearerAuth(StaticTokenProvider("SECRET-TOKEN")),
        FizzyConfig(baseUrl = baseUrl, enableRetry = false),
        NoopHooks, engine, null,
    )

    /** Every spelling refused for [reason]; a miss names the spelling and what happened instead. */
    private fun assertBuilderRefuses(urls: List<String>, reason: String) {
        val misses = urls.mapNotNull { url ->
            val outcome = try {
                build(url, MockEngine { respond("[]", HttpStatusCode.OK, json) }).close()
                "built"
            } catch (e: IllegalArgumentException) {
                if (e.message!!.startsWith(reason)) null else "refused: ${e.message}"
            } catch (e: Exception) {
                "${e::class.simpleName}: ${e.message}"
            }
            outcome?.let { "${url.escaped()} -> $it" }
        }
        assertTrue(misses.isEmpty(), "${misses.size} of ${urls.size} not refused:\n" + misses.joinToString("\n"))
    }

    @Test
    fun theBuilderRefusesAnEmptyHost() =
        assertBuilderRefuses(emptyHosts, "Base URL must name its host")

    @Test
    fun theBuilderRefusesWhitespaceOrControlCharactersInTheAuthority() =
        assertBuilderRefuses(blankHosts, "Base URL must not contain whitespace or control characters")

    @Test
    fun aRefusalNeverQuotesTheUrlsPasswordOrQuery() {
        for ((url, reason) in listOf(
            "https://user:PASS-MARK@ /?sig=QUERY-MARK" to "Base URL must not contain whitespace",
            "https://user:PASS-MARK@/?sig=QUERY-MARK" to "Base URL must name its host",
            "https://user:PASS-MARK@app.fizzy.do:port/?sig=QUERY-MARK" to "Base URL could not be parsed",
            "http://user:PASS-MARK@evil.example.com/?sig=QUERY-MARK" to "Base URL must use HTTPS: http://evil.example.com",
        )) {
            val e = assertFailsWith<IllegalArgumentException>(reason) {
                build(url, MockEngine { respond("[]", HttpStatusCode.OK, json) })
            }
            assertTrue(e.message!!.startsWith(reason), "$reason: ${e.message}")
            assertTrue("MARK" !in e.stackTraceToString(), "$reason: ${e.stackTraceToString()}")
        }
    }

    @Test
    fun namedHostsStillBuild() = runTest {
        for (url in listOf(
            "https://app.fizzy.do",
            "https://APP.fizzy.do:443/",
            "https://app.fizzy.do/prefix",
            "https://app.fizzy.do/a%20b",
            "http://localhost:3006",
            "http://LOCALHOST:3006",
            "http://127.0.0.1:3006",
            "http://[::1]:3006",
            "http://fizzy.localhost:3006",
            "https://localhost",
        )) {
            val seen = mutableListOf<HttpRequestData>()
            val c = build(url, MockEngine { req -> seen += req; respond("[]", HttpStatusCode.OK, json) })
            c.forAccount("12345").boards.list()
            assertEquals("Bearer SECRET-TOKEN", seen.single().headers[HttpHeaders.Authorization], url)
            c.close()
        }
    }

    @Test
    fun theDefaultPathRefusesABaseUrlWithNoHostBeforeSending() = runTest {
        val misses = mutableListOf<String>()
        for (url in emptyHosts) {
            val sent = mutableListOf<String>()
            val events = mutableListOf<String>()
            val hooks = object : FizzyHooks {
                override fun onRequestStart(info: RequestInfo) { events += "start" }
                override fun onRequestEnd(info: RequestInfo, result: RequestResult) { events += "end" }
            }
            val engine = MockEngine { req ->
                sent += "${req.url.host} ${req.headers[HttpHeaders.Authorization]}"
                respond("[]", HttpStatusCode.OK, json)
            }
            val c = FizzyClient(
                BearerAuth(StaticTokenProvider("SECRET-TOKEN")),
                FizzyConfig(baseUrl = url, enableRetry = false),
                hooks, engine, null,
            )
            val account = c.forAccount("12345")
            // An account GET, a root GET and a write: the default path's sends.
            for (name in listOf("boards.list", "identity.me", "boards.delete")) {
                val outcome = try {
                    when (name) {
                        "boards.list" -> account.boards.list()
                        "identity.me" -> account.identity.me()
                        else -> account.boards.delete("1")
                    }
                    "completed"
                } catch (e: FizzyException.Usage) {
                    if (e.message!!.startsWith("Refusing to send a request off the Fizzy origin")) null else "usage: ${e.message}"
                } catch (e: Exception) {
                    "${e::class.simpleName}: ${e.message}"
                }
                outcome?.let { misses += "$url $name -> $it" }
            }
            if (sent.isNotEmpty()) misses += "$url sent: $sent"
            // Refused inside the attempt, so each start still pairs with its end.
            if (events != List(3) { listOf("start", "end") }.flatten()) misses += "$url hooks: $events"
            c.close()
        }
        assertTrue(misses.isEmpty(), "${misses.size} misses over ${emptyHosts.size} base URLs:\n" + misses.joinToString("\n"))
    }

    @Test
    fun theDefaultPathStillSendsOnTheBaseOrigin() = runTest {
        val seen = mutableListOf<HttpRequestData>()
        val c = unchecked("https://app.fizzy.do", MockEngine { req -> seen += req; respond("[]", HttpStatusCode.OK, json) })
        c.forAccount("12345").boards.list()
        assertEquals("https://app.fizzy.do/12345/boards.json", seen.single().url.toString())
        c.close()
    }

    private fun String.escaped(): String =
        buildString { this@escaped.forEach { if (it.code < 0x20 || it.code in 0x7F..0xA0) append("\\u").append(it.code.toString(16).padStart(4, '0')) else append(it) } }
}
