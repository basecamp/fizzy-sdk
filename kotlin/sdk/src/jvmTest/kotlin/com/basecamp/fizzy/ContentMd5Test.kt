package com.basecamp.fizzy

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * Content-MD5 against conformance/vectors/content-md5.json, each case fed
 * whole, a byte at a time, and in 7, 64 and the rest.
 */
class ContentMd5Test {

    private fun repoRoot(): File {
        var dir: File? = File("").absoluteFile
        while (dir != null && !File(dir, "openapi.json").exists()) dir = dir.parentFile
        return checkNotNull(dir) { "no openapi.json above ${File("").absolutePath}" }
    }

    private fun digest(input: ByteArray, chunks: List<Int>): String {
        val md5 = platformMd5()
        var at = 0
        for (size in chunks) {
            val n = minOf(size, input.size - at)
            if (n <= 0) break
            md5.update(input, at, n)
            at += n
        }
        if (at < input.size) md5.update(input, at, input.size - at)
        return base64Md5(md5.digest())
    }

    @Test
    fun everyVectorWholeByteAtATimeAndInUnevenChunks() {
        val cases = Json.parseToJsonElement(File(repoRoot(), "conformance/vectors/content-md5.json").readText())
            .jsonObject["cases"]!!.jsonArray
        assertTrue(cases.size >= 5, "vectors read: ${cases.size}")
        for (element in cases) {
            val case = element.jsonObject
            val name = case["name"]!!.jsonPrimitive.content
            val input = case["utf8"]?.jsonPrimitive?.content?.encodeToByteArray()
                ?: case["repeat"]!!.jsonObject.let { r ->
                    val byte = r["byte"]?.jsonPrimitive?.content ?: r["char"]!!.jsonPrimitive.content
                    ByteArray(r["count"]!!.jsonPrimitive.int) { byte[0].code.toByte() }
                }
            val expected = case["contentMD5"]!!.jsonPrimitive.content
            assertEquals(expected, contentMD5(input), "$name whole")
            assertEquals(expected, digest(input, List(input.size) { 1 }), "$name byte at a time")
            assertEquals(expected, digest(input, listOf(7, 64)), "$name 7/64/rest")
        }
    }
}
