package com.basecamp.fizzy.generator

import kotlin.test.Test
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.serialization.json.*

/**
 * A request body member that is itself an object (CreateDirectUpload's `blob`)
 * gets a typed class of its own, and the service writes its members under the
 * member's wire name, instead of taking an untyped JsonObject the caller fills
 * with wire keys by hand.
 */
class NestedBodyTest {

    private val api = OpenApiParser(
        buildJsonObject {
            putJsonObject("components") {
                putJsonObject("schemas") {
                    putJsonObject("UploadRequestContent") {
                        put("type", "object")
                        putJsonObject("properties") {
                            putJsonObject("blob") { put("\$ref", "#/components/schemas/Blob") }
                        }
                        putJsonArray("required") { add("blob") }
                    }
                    putJsonObject("Blob") {
                        put("type", "object")
                        putJsonObject("properties") {
                            putJsonObject("file_name") { put("type", "string") }
                            putJsonObject("byte_size") { put("type", "integer"); put("format", "int64") }
                            putJsonObject("note") { put("type", "string") }
                        }
                        putJsonArray("required") { add("file_name"); add("byte_size") }
                    }
                }
            }
            putJsonObject("paths") {}
        }
    )

    private val op = OperationParser(api).parseOperation(
        "/{accountId}/uploads",
        "post",
        buildJsonObject {
            put("operationId", "CreateUpload")
            putJsonObject("requestBody") {
                put("required", true)
                putJsonObject("content") {
                    putJsonObject("application/json") {
                        putJsonObject("schema") { put("\$ref", "#/components/schemas/UploadRequestContent") }
                    }
                }
            }
            putJsonObject("responses") { putJsonObject("204") { put("description", "ok") } }
        },
    )

    private val service = ServiceDefinition("Uploads", "UploadsService", mutableListOf(op), mutableSetOf())

    @Test
    fun theNestedMemberGetsATypedClass() {
        val types = TypeEmitter().generateTypes(mapOf("Uploads" to service))
        assertTrue("val blob: Blob" in types, types)
        assertTrue("data class Blob(" in types, types)
        assertTrue("val fileName: String" in types, types)
        assertTrue("val byteSize: Long" in types, types)
        assertTrue("val note: String? = null" in types, types)
    }

    @Test
    fun aNestedClassThatWouldShadowAModelIsRefused() {
        assertFailsWith<IllegalArgumentException> { checkModelClassNames(listOf(service), setOf("Blob")) }
    }

    @Test
    fun aRecursiveBodyIsRefusedByName() {
        val recursive = OpenApiParser(
            buildJsonObject {
                putJsonObject("components") {
                    putJsonObject("schemas") {
                        putJsonObject("NodeRequestContent") {
                            put("type", "object")
                            putJsonObject("properties") { putJsonObject("node") { put("\$ref", "#/components/schemas/Node") } }
                        }
                        putJsonObject("Node") {
                            put("type", "object")
                            putJsonObject("properties") {
                                putJsonObject("name") { put("type", "string") }
                                putJsonObject("child") { put("\$ref", "#/components/schemas/Node") }
                            }
                        }
                    }
                }
                putJsonObject("paths") {}
            }
        )
        val error = assertFailsWith<IllegalArgumentException> {
            OperationParser(recursive).parseOperation(
                "/{accountId}/nodes",
                "post",
                buildJsonObject {
                    put("operationId", "CreateNode")
                    putJsonObject("requestBody") {
                        putJsonObject("content") {
                            putJsonObject("application/json") {
                                putJsonObject("schema") { put("\$ref", "#/components/schemas/NodeRequestContent") }
                            }
                        }
                    }
                    putJsonObject("responses") { putJsonObject("204") { put("description", "ok") } }
                },
            )
        }
        assertTrue("Node" in error.message!!, error.message)
    }

    @Test
    fun aNestedMemberWithNoSerializerIsRefusedByName() {
        val api = OpenApiParser(
            buildJsonObject {
                putJsonObject("components") {
                    putJsonObject("schemas") {
                        putJsonObject("OuterRequestContent") {
                            put("type", "object")
                            putJsonObject("properties") { putJsonObject("inner") { put("\$ref", "#/components/schemas/Inner") } }
                        }
                        putJsonObject("Inner") {
                            put("type", "object")
                            putJsonObject("properties") {
                                putJsonObject("rows") {
                                    put("type", "array")
                                    putJsonObject("items") { put("type", "array"); putJsonObject("items") { put("type", "object") } }
                                }
                            }
                        }
                    }
                }
                putJsonObject("paths") {}
            }
        )
        val error = assertFailsWith<IllegalArgumentException> {
            OperationParser(api).parseOperation(
                "/{accountId}/outer",
                "post",
                buildJsonObject {
                    put("operationId", "CreateOuter")
                    putJsonObject("requestBody") {
                        putJsonObject("content") {
                            putJsonObject("application/json") {
                                putJsonObject("schema") { put("\$ref", "#/components/schemas/OuterRequestContent") }
                            }
                        }
                    }
                    putJsonObject("responses") { putJsonObject("204") { put("description", "ok") } }
                },
            )
        }
        assertTrue("Inner.rows" in error.message!!, error.message)
    }

    @Test
    fun theServiceWritesTheNestedMembersUnderTheirWireNames() {
        val source = ServiceEmitter(api).generateService(service)
        assertTrue("put(\"blob\", kotlinx.serialization.json.buildJsonObject {" in source, source)
        assertTrue("put(\"file_name\", kotlinx.serialization.json.JsonPrimitive(body.blob.fileName))" in source, source)
        assertTrue("body.blob.note?.let { put(\"note\", kotlinx.serialization.json.JsonPrimitive(it)) }" in source, source)
    }
}
