package com.basecamp.fizzy

import com.basecamp.fizzy.auth.MagicLinkFlow
import com.basecamp.fizzy.generated.boards
import io.ktor.client.engine.mock.*
import io.ktor.client.request.HttpRequestData
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * Development HTTP hosts: listed hosts are exempt from HTTPS only, by exact
 * case-insensitive host match on any port, and never from a same-origin check.
 */
class DevelopmentHttpHostsTest {
    private val dev = "fizzy.10.0.1.1.nip.io"
    private val storage = "storage.fizzy.10.0.1.1.nip.io"
    private val devBase = "http://$dev:3006"
    private val json = headersOf(HttpHeaders.ContentType, "application/json")
    private val board = """{"id":"1","name":"B","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"$devBase/12345/boards/1"}"""

    private fun client(
        baseUrl: String,
        hosts: Set<String>,
        engine: MockEngine = MockEngine { respond("[]", HttpStatusCode.OK, json) },
    ) = FizzyClient {
        accessToken("secret-token")
        this.baseUrl = baseUrl
        developmentHttpHosts = hosts
        this.engine = engine
        enableRetry = false
    }

    /** Refused for the reason named: the HTTPS requirement, not some other builder check. */
    private fun refusedForHttps(baseUrl: String, hosts: Set<String>, build: () -> Any = { client(baseUrl, hosts) }) {
        val e = assertFailsWith<IllegalArgumentException>("$baseUrl with $hosts") { build() }
        assertTrue(e.message!!.startsWith("Base URL must use HTTPS"), "$baseUrl with $hosts: ${e.message}")
    }

    private fun malformed(build: () -> Any, entry: String) {
        val e = assertFailsWith<IllegalArgumentException>("entry \"$entry\"") { build() }
        assertTrue(e.message!!.startsWith("developmentHttpHosts entry must be a bare host"), "entry \"$entry\": ${e.message}")
    }

    @Test
    fun aListedHttpBaseConstructsAndItsRequestIsSentWithTheCredential() = runTest {
        val seen = mutableListOf<HttpRequestData>()
        val c = client(devBase, setOf(dev), MockEngine { req -> seen += req; respond("[]", HttpStatusCode.OK, json) })
        c.forAccount("12345").boards.list()
        assertEquals(listOf("$devBase/12345/boards.json"), seen.map { it.url.toString() })
        assertEquals("Bearer secret-token", seen.single().headers[HttpHeaders.Authorization])
        c.close()
    }

    @Test
    fun theDefaultIsEmptyAndAnUnlistedHttpHostIsStillRefused() {
        assertEquals(emptySet(), FizzyConfig().developmentHttpHosts)
        assertEquals(emptySet(), FizzyClientBuilder().developmentHttpHosts)
        refusedForHttps(devBase, emptySet())
        refusedForHttps("http://evil.example.com", setOf(dev))
    }

    @Test
    fun listingOneHostDoesNotAdmitAnotherOrItsSubdomain() {
        refusedForHttps("http://other.test:3006", setOf(dev))
        refusedForHttps("http://$storage:3006", setOf(dev))
        // Nor the parent of a listed subdomain, nor a host the listed one ends with.
        refusedForHttps(devBase, setOf(storage))
        refusedForHttps("http://evil$dev:3006", setOf(dev))
    }

    @Test
    fun matchIsCaseInsensitiveOnBothSides() {
        client("http://Fizzy.10.0.1.1.NIP.io:3006", setOf(dev)).close()
        client(devBase, setOf(dev.uppercase())).close()
    }

    @Test
    fun anyPortOnAListedHostIsAccepted() {
        for (base in listOf("http://$dev", "http://$dev:80", "http://$dev:3006", "http://$dev:65000")) {
            client(base, setOf(dev)).close()
        }
    }

    @Test
    fun anIpv4LiteralEntryIsAccepted() {
        client("http://192.168.1.5:3006", setOf("192.168.1.5")).close()
    }

    @Test
    fun malformedEntriesFailConstruction() {
        val bad = listOf(
            "", " ", "http://$dev", "https://$dev", "$dev:3006", "$dev/", "$dev/path", "*", "*.nip.io",
            "user@$dev", "user:pw@$dev", "$dev?x", "$dev#f", " $dev", "$dev\\evil", "[::1]",
        )
        for (entry in bad) {
            // An https base, so the entry, not the scheme, is what fails.
            malformed({ client("https://fizzy.do", setOf(dev, entry)) }, entry)
            malformed({ FizzyConfig(developmentHttpHosts = setOf(entry)) }, entry)
        }
    }

    @Test
    fun theHostComparedIsTheOneTheUrlParserYields() {
        val hosts = setOf(dev)
        assertTrue(permitsCleartext("$devBase/x", hosts))
        assertFalse(permitsCleartext("http://$dev@evil.test/x", hosts))
        assertFalse(permitsCleartext("http://$dev:3006@evil.test/x", hosts))
        assertFalse(permitsCleartext("http://evil.test/$dev", hosts))
        assertFalse(permitsCleartext("ws://$dev:3006/cable", hosts))
        assertFalse(permitsCleartext("$dev/x", hosts))
        refusedForHttps("http://$dev@evil.test", hosts)
        // Localhost needs no listing, and an empty listing does not change it.
        assertTrue(permitsCleartext("http://localhost:3000/x", emptySet()))
        assertFalse(permitsCleartext("$devBase/x", emptySet()))
    }

    @Test
    fun aContinuationOnTheListedBaseOriginIsReadButOneOnAnotherListedHostIsRefusedBeforeAnySend() = runTest {
        val seen = mutableListOf<HttpRequestData>()
        val c = client(devBase, setOf(dev, storage), MockEngine { req -> seen += req; respond("[$board]", HttpStatusCode.OK, json) })
        val boards = c.forAccount("12345").boards
        boards.listPage(continuation = "$devBase/12345/boards.json?page=2")
        assertEquals(listOf("$devBase/12345/boards.json?page=2"), seen.map { it.url.toString() })
        assertEquals("Bearer secret-token", seen.single().headers[HttpHeaders.Authorization])

        for (url in listOf("http://$storage:3006/12345/boards.json?page=2", "http://$dev:3007/12345/boards.json?page=2")) {
            val e = assertFailsWith<FizzyException.Usage>(url) { boards.listPage(continuation = url) }
            assertTrue(e.message!!.contains("different origin"), "$url: ${e.message}")
        }
        assertEquals(1, seen.size)
        c.close()
    }

    @Test
    fun aPaginationLinkToAnotherListedHostIsNotFollowed() = runTest {
        val seen = mutableListOf<String>()
        val c = client(devBase, setOf(dev, storage), MockEngine { req ->
            seen += req.url.host
            respond("[$board]", HttpStatusCode.OK, headersOf(
                HttpHeaders.ContentType to listOf("application/json"),
                "Link" to listOf("<http://$storage:3006/12345/boards.json?page=2>; rel=\"next\""),
            ))
        })
        val e = assertFailsWith<FizzyException.Validation> { c.forAccount("12345").boards.list() }
        assertTrue(e.message!!.contains("Cross-origin pagination link rejected"), e.message)
        assertEquals(listOf(dev), seen)
        c.close()
    }

    @Test
    fun aSameOriginPaginationLinkOnTheListedBaseIsFollowed() = runTest {
        val seen = mutableListOf<String>()
        val c = client(devBase, setOf(dev), MockEngine { req ->
            seen += req.url.toString()
            if (seen.size == 1) {
                respond("[$board]", HttpStatusCode.OK, headersOf(
                    HttpHeaders.ContentType to listOf("application/json"),
                    "Link" to listOf("<$devBase/12345/boards.json?page=2>; rel=\"next\""),
                ))
            } else {
                respond("[]", HttpStatusCode.OK, json)
            }
        })
        c.forAccount("12345").boards.list()
        assertEquals(listOf("$devBase/12345/boards.json", "$devBase/12345/boards.json?page=2"), seen)
        c.close()
    }

    @Test
    fun anHttpsBaseIsNotRedirectedOrPagedDownToAListedHttpHost() = runTest {
        // Redirect: the https -> http downgrade is refused before the hop is sent.
        val sent = mutableListOf<String>()
        val c = client("https://$dev", setOf(dev), MockEngine { req ->
            sent += req.url.toString()
            respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "http://$dev:3006/12345/boards/1.json"))
        })
        val redirect = assertFailsWith<FizzyException.Usage> { c.forAccount("12345").boards.get("1") }
        assertTrue(redirect.message!!.contains("Redirect off the Fizzy origin to http://$dev:3006"), redirect.message)
        assertEquals(1, sent.size, sent.toString())
        assertTrue(sent.single().startsWith("https://"), sent.single())
        c.close()

        // Link: an http next on an https base is another origin, so never followed.
        val paged = mutableListOf<String>()
        val p = client("https://$dev", setOf(dev), MockEngine { req ->
            paged += req.url.toString()
            respond("[$board]", HttpStatusCode.OK, headersOf(
                HttpHeaders.ContentType to listOf("application/json"),
                "Link" to listOf("<http://$dev/12345/boards.json?page=2>; rel=\"next\""),
            ))
        })
        val link = assertFailsWith<FizzyException.Validation> { p.forAccount("12345").boards.list() }
        assertTrue(link.message!!.contains("Cross-origin pagination link rejected: http://$dev"), link.message)
        assertEquals(1, paged.size, paged.toString())
        p.close()
    }

    @Test
    fun anAppExecutorClientAndTheDefaultExecutorTakeTheOption() = runTest {
        val sent = mutableListOf<HttpRequestData>()
        val stack = DefaultExecutor {
            accessToken("secret-token")
            baseUrl = devBase
            developmentHttpHosts = setOf(dev, storage)
            engine = MockEngine { req -> sent += req; respond("[]", HttpStatusCode.OK, json) }
            enableRetry = false
        }
        val c = FizzyClient {
            baseUrl = devBase
            developmentHttpHosts = setOf(dev, storage)
            executor = RequestExecutor { stack.execute(it) }
        }
        c.forAccount("12345").boards.list()
        assertEquals(listOf("$devBase/12345/boards.json"), sent.map { it.url.toString() })
        assertEquals("Bearer secret-token", sent.single().headers[HttpHeaders.Authorization])

        // The default executor is handed a request for another listed host: refused, nothing sent.
        val foreign = ExecutorRequest(
            OperationInfo(service = "Boards", operation = "ListBoards", resourceType = "board", isMutation = false),
            HttpMethod.Get, "http://$storage:3006/12345/boards.json", Headers.Empty, null, true,
            RequestOptions.Default, RetryPolicy.OPERATION_DEFAULT,
        )
        val e = assertFailsWith<FizzyException.Usage> { stack.execute(foreign) }
        assertTrue(e.message!!.contains("off the Fizzy origin"), e.message)
        assertEquals(1, sent.size)
        stack.close()

        // Unlisted, both builders refuse the http base.
        refusedForHttps(devBase, emptySet()) { DefaultExecutor { accessToken("t"); baseUrl = devBase; engine = MockEngine { respondOk() } } }
        refusedForHttps(devBase, emptySet()) { FizzyClient { baseUrl = devBase; executor = RequestExecutor { error("unreached") } } }
    }

    @Test
    fun theMagicLinkFlowTakesTheOption() = runTest {
        val seen = mutableListOf<HttpRequestData>()
        val engine = MockEngine { req ->
            seen += req
            respond("""{"pending_authentication_token":"pend-1"}""", HttpStatusCode.Created, json)
        }
        val flow = MagicLinkFlow(baseUrl = devBase, engine = engine, developmentHttpHosts = setOf(dev))
        assertEquals("pend-1", flow.requestMagicLink("ada@example.com").pendingAuthenticationToken)
        assertEquals(listOf("$devBase/session.json"), seen.map { it.url.toString() })
        flow.close()

        refusedForHttps(devBase, emptySet()) { MagicLinkFlow(baseUrl = devBase, engine = engine) }
        refusedForHttps("http://$storage:3006", setOf(dev)) {
            MagicLinkFlow(baseUrl = "http://$storage:3006", engine = engine, developmentHttpHosts = setOf(dev))
        }
        malformed({ MagicLinkFlow(baseUrl = "https://fizzy.do", engine = engine, developmentHttpHosts = setOf("$dev:3006")) }, "$dev:3006")
    }

    @Test
    fun theMagicLinkFlowKeepsItsOwnCopyOfTheHosts() = runTest {
        val engine = MockEngine { req ->
            if (req.url.encodedPath.endsWith("/session.json")) {
                respond("""{"pending_authentication_token":"pend-1"}""", HttpStatusCode.Created, json)
            } else {
                respond("""{"session_token":"st","requires_signup_completion":false}""", HttpStatusCode.OK, json)
            }
        }
        val hosts = mutableSetOf(dev)
        val flow = MagicLinkFlow(baseUrl = devBase, engine = engine, developmentHttpHosts = hosts)
        flow.requestMagicLink("ada@example.com")
        hosts.clear()
        // The redeem step builds its own client: it reads the flow's copy, not the cleared set.
        assertEquals("st", flow.redeemMagicLink("123456").sessionToken)
        flow.close()
    }
}
