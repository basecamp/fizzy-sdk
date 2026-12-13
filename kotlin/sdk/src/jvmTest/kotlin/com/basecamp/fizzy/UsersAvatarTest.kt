package com.basecamp.fizzy

import com.basecamp.fizzy.generated.services.UpdateUserBody
import com.basecamp.fizzy.generated.users
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * UpdateUser sends only the fields it is given: an avatar alone (an upload's
 * signed id) leaves the name untouched, and a name alone the avatar
 * (go/pkg/fizzy/users_avatar_test.go).
 */
class UsersAvatarTest {

    private val user = """{"id":"u1","name":"Kevin","role":"admin","active":true,""" +
        """"email_address":"kevin@example.com","created_at":"2026-01-01T00:00:00Z",""" +
        """"url":"https://app.fizzy.do/999/users/u1","avatar_url":"https://app.fizzy.do/999/users/u1/avatar"}"""

    private suspend fun sentBody(body: UpdateUserBody): JsonObject {
        var sent: ByteArray? = null
        val engine = MockEngine { request ->
            assertEquals("PATCH", request.method.value)
            assertEquals("/999/users/u1", request.url.encodedPath)
            sent = request.body.toByteArray()
            respond(user, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
        }
        val client = FizzyClient { accessToken("t"); baseUrl = "https://fizzy.do"; this.engine = engine }
        client.forAccount("999").users.update("u1", body)
        return Json.parseToJsonElement(sent!!.decodeToString()).jsonObject
    }

    @Test
    fun anAvatarAloneSendsExactlyTheAvatar() = runTest {
        assertEquals(JsonObject(mapOf("avatar" to JsonPrimitive("signed-123"))), sentBody(UpdateUserBody(avatar = "signed-123")))
    }

    @Test
    fun aNameAloneSendsNoAvatar() = runTest {
        assertEquals(JsonObject(mapOf("name" to JsonPrimitive("Kev"))), sentBody(UpdateUserBody(name = "Kev")))
    }
}
