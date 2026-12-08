package com.basecamp.fizzy

import com.basecamp.fizzy.generated.uploads
import com.basecamp.fizzy.generated.services.CreateDirectUploadBody
import com.basecamp.fizzy.generated.services.DirectUploadBlob
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import io.ktor.http.content.TextContent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

/**
 * CreateDirectUpload's wire contract, from Rails' DirectUploadsController: the
 * file's fields go under `blob` (`params.expect(blob: [...])`), and the response
 * carries `signed_id`, `attachable_sgid` and the storage service's upload headers
 * keyed by HTTP header name, every one of which the PUT to storage must send.
 */
class UploadsTest {

    private val directUpload = """{"id":"blob-1","key":"k1","filename":"a.png","content_type":"image/png","byte_size":3,"checksum":"rL0Y20zC+Fzt72VPzMSk2A==","direct_upload":{"url":"https://storage.example.com/upload","headers":{"Content-Type":"image/png","Content-MD5":"rL0Y20zC+Fzt72VPzMSk2A==","Content-Disposition":"inline; filename=\"a.png\"","x-amz-meta-custom_key":"v1"}},"signed_id":"signed-123","attachable_sgid":"sgid-456"}"""

    private val body = CreateDirectUploadBody(
        blob = DirectUploadBlob(filename = "a.png", contentType = "image/png", byteSize = 3, checksum = "rL0Y20zC+Fzt72VPzMSk2A=="),
    )

    @Test
    fun createDirectSendsTheFileUnderBlobAndKeepsEveryUploadHeader() = runTest {
        val sent = mutableListOf<String>()
        val paths = mutableListOf<String>()
        val client = FizzyClient {
            accessToken("test-token")
            baseUrl = "https://fizzy.do"
            engine = MockEngine { request ->
                paths += request.url.encodedPath
                sent += (request.body as TextContent).text
                respond(directUpload, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
            }
            enableRetry = false
        }

        val upload = client.forAccount("999").uploads.createDirect(body)

        assertEquals(listOf("/999/rails/active_storage/direct_uploads"), paths)
        assertEquals(
            Json.parseToJsonElement("""{"blob":{"filename":"a.png","content_type":"image/png","byte_size":3,"checksum":"rL0Y20zC+Fzt72VPzMSk2A=="}}"""),
            Json.parseToJsonElement(sent.single()),
        )
        assertEquals("signed-123", upload.signedId)
        assertEquals("sgid-456", upload.attachableSgid)
        assertEquals(
            mapOf(
                "Content-Type" to "image/png",
                "Content-MD5" to "rL0Y20zC+Fzt72VPzMSk2A==",
                "Content-Disposition" to "inline; filename=\"a.png\"",
                "x-amz-meta-custom_key" to "v1",
            ),
            upload.directUpload.headers.mapValues { it.value.jsonPrimitive.content },
        )
        client.close()
    }

    @Test
    fun createDirectSurfacesAValidationError() = runTest {
        val client = FizzyClient {
            accessToken("test-token")
            baseUrl = "https://fizzy.do"
            engine = MockEngine { respond("""{"error":"Validation failed"}""", HttpStatusCode.UnprocessableEntity, headersOf(HttpHeaders.ContentType, "application/json")) }
            enableRetry = false
        }
        assertFailsWith<FizzyException> { client.forAccount("999").uploads.createDirect(body) }
        client.close()
    }
}
