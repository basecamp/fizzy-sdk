package com.basecamp.fizzy

import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respondOk
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlin.test.fail

/**
 * The URL resolver's shared conformance vectors
 * (conformance/vectors/url-resolution.json), every case, every field: the
 * outcome, the account, and for a resource its kind, operation, anchor and each
 * param's name, type, value and order.
 */
class ResolveUrlConformanceTest {

    private val root: File = generateSequence(File("").absoluteFile) { it.parentFile }
        .first { File(it, "openapi.json").isFile && File(it, "conformance/vectors").isDirectory }

    private val vectors = Json.parseToJsonElement(File(root, "conformance/vectors/url-resolution.json").readText()).jsonObject

    private fun JsonObject.string(key: String): String? = (this[key] as? JsonPrimitive)?.contentOrNull

    @Test
    fun everyVector() {
        val defaults = vectors["defaults"]!!.jsonObject
        val cases = vectors["cases"]!!.jsonArray.map { it.jsonObject }
        assertTrue(cases.isNotEmpty(), "no cases")

        val clients = HashMap<String, FizzyClient>()
        val failures = mutableListOf<String>()
        for (case in cases) {
            val baseUrl = case.string("base_url") ?: defaults.string("base_url")!!
            val accountId = case.string("account_id") ?: defaults.string("account_id")!!
            val client = clients.getOrPut(baseUrl) {
                FizzyClient {
                    accessToken("test")
                    this.baseUrl = baseUrl
                    engine = MockEngine { respondOk("") }
                }
            }
            runCatching { check(client.forAccount(accountId), case) }
                .exceptionOrNull()
                ?.let { failures += "${case.string("name")}: ${it.message}" }
        }
        clients.values.forEach { it.close() }
        if (failures.isNotEmpty()) {
            fail("${failures.size} of ${cases.size} vectors failed:\n" + failures.joinToString("\n"))
        }
        println("url-resolution: ${cases.size} of ${cases.size} vectors pass")
    }

    private fun check(account: AccountClient, case: JsonObject) {
        val url = case.string("url")!!
        val origins = case["origins"]?.jsonArray?.map { it.jsonPrimitive.content } ?: emptyList()
        val expect = case["expect"]!!.jsonObject
        val outcome = expect.string("outcome")

        if (outcome == "origins_error") {
            val error = runCatching { account.resolveUrl(url, origins) }.exceptionOrNull()
            assertTrue(error is FizzyException.Usage, "want a usage error, got ${error ?: "a result"}")
            return
        }
        val got = account.resolveUrl(url, origins)
        val accountId = expect.string("account_id")
        val want: ResolvedUrl = when (outcome) {
            "resource" -> ResolvedUrl.Resource(
                kind = ResourceKind.valueOf(expect.string("kind")!!),
                accountId = accountId!!,
                params = expect["params"]!!.jsonArray.map { p ->
                    val (name, value) = p.jsonArray.let { it[0].jsonPrimitive.content to it[1].jsonPrimitive }
                    if (value.isString) {
                        ResourceParam.Id(name, value.content)
                    } else {
                        ResourceParam.Integer(name, value.longOrNull ?: error("$name is not an integer: $value"))
                    }
                },
                anchor = expect.string("anchor"),
            )
            "other_account" -> ResolvedUrl.OtherAccount(accountId!!)
            "unrecognized" -> ResolvedUrl.Unrecognized(accountId)
            "foreign" -> ResolvedUrl.Foreign
            "invalid" -> ResolvedUrl.Invalid
            else -> error("unknown outcome $outcome")
        }
        assertEquals(want, got)
        if (got is ResolvedUrl.Resource) assertEquals(expect.string("operation"), got.operation)
    }
}
