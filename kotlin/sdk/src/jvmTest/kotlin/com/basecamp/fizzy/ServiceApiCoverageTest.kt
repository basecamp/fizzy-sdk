package com.basecamp.fizzy

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlin.test.fail

/**
 * Every member of a generated `<Name>Api` interface has a throwing body, so a
 * generated service that omitted one would compile and throw
 * NotImplementedError in production instead of making the request.
 * `override` catches a drifted signature, not an omitted one; this holds the
 * roster: each interface member must be overridden on its service class.
 *
 * The other direction holds too: every public method on a service class is
 * an override of an interface member, so a caller holding the interface type
 * reaches all of it and a fake can answer all of it. A sibling the class
 * gains that the interface emitter does not learn about fails here by name.
 *
 * The scan reads the emitter's one member shape. Any declaration in the
 * interface outside that shape fails the test rather than being skipped, so a
 * change to the emitter's output has to come back here.
 */
class ServiceApiCoverageTest {
    private fun repoRoot(): File {
        var dir: File? = File(".").absoluteFile
        while (dir != null && !File(dir, "openapi.json").isFile) dir = dir.parentFile
        return requireNotNull(dir) { "could not locate repo root from ${File(".").absolutePath}" }
    }

    private val member = Regex("""^    suspend fun (\w+)\((.*)\): (.+) =$""")
    // Any non-comment line naming `fun`, `val` or `var` is a declaration,
    // whatever annotations, modifiers or type parameters it carries: one
    // outside the generator's shape fails rather than being skipped.
    private val declaration = Regex("""\b(?:fun|val|var)\b""")
    private fun isComment(line: String) = line.trimStart().let { it.startsWith("*") || it.startsWith("/*") || it.startsWith("//") }
    private val classFunction = Regex("""^    override suspend fun (\w+)\(.*""")

    @Test
    fun everyInterfaceMemberIsOverriddenOnItsService() {
        val dir = File(repoRoot(), "kotlin/sdk/src/commonMain/kotlin/com/basecamp/fizzy/generated/services")
        val files = dir.listFiles { f -> f.extension == "kt" && f.name != "Types.kt" }.orEmpty()
        assertTrue(files.size >= 16, "expected the generated services under ${dir.absolutePath}")

        var checked = 0
        var pages = 0
        var classMethods = 0
        for (file in files) {
            val lines = file.readLines()
            val start = lines.indexOfFirst { Regex("""^interface \w+Api \{$""").matches(it) }
            assertTrue(start >= 0, "${file.name}: no generated Api interface")
            val api = Regex("""^interface (\w+Api) \{$""").find(lines[start])!!.groupValues[1]
            val end = (start until lines.size).first { lines[it] == "}" }
            val classText = lines.drop(end + 1).joinToString("\n")
            val header = Regex("""^class \w+Service\(client: AccountClient\) : BaseService\(client\), (\w+Api) \{$""", RegexOption.MULTILINE)
                .find(classText) ?: fail("${file.name}: service does not implement an Api")
            assertEquals(api, header.groupValues[1], "${file.name}: service implements the wrong Api")

            for (line in lines.subList(start + 1, end)) {
                if (isComment(line) || !declaration.containsMatchIn(line)) continue
                val m = member.matchEntire(line)
                    ?: fail("${file.name}: interface declaration outside the generated shape: $line")
                val (name, params, returnType) = m.destructured
                // The interface declares the defaults; an override restates none.
                val stripped = params.replace(" = null", "").replace(" = RequestOptions.Default", "")
                assertTrue(" = " !in stripped, "${file.name}: a default this test cannot strip: $line")
                val expected = "\n    override suspend fun $name($stripped): $returnType {"
                assertTrue(classText.contains(expected), "${file.name}: missing \"${expected.trim()}\"")
                checked++
                if (name.endsWith("Page")) pages++
            }

            // Class -> interface: a public method that is not an override is
            // not on the interface. `override` itself makes the compiler hold
            // the signature to a member, so the modifier is the whole check.
            val classBody = classText.substring(header.range.last + 1).substringBefore("\n}\n")
            // The generated class declares nothing but these overrides, so
            // every function declaration in its body must be one.
            for (line in classBody.lines()) {
                if (isComment(line) || !Regex("""\bfun\b""").containsMatchIn(line)) continue
                classFunction.matchEntire(line)
                    ?: fail("${file.name}: a function declaration that is not an override of $api: ${line.trim()}")
                classMethods++
            }
        }
        // 112 operations and their 13 page siblings.
        assertTrue(checked >= 125, "checked only $checked members")
        assertTrue(pages >= 13, "checked only $pages page siblings")
        assertTrue(classMethods >= checked, "checked only $classMethods class methods against $checked members")
    }
}
