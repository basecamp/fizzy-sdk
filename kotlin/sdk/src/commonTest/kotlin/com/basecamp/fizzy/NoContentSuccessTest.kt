package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.models.Board
import com.basecamp.fizzy.generated.services.BoardsApi
import com.basecamp.fizzy.generated.services.UpdateBoardBody
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import io.ktor.http.content.TextContent
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertNull

/**
 * UpdateBoard carries `x-fizzy-no-content-success`: Fizzy answers 200 with the
 * board, or 204 with no body when the update removes the caller's own access
 * to it (boards_controller#update, `head :no_content`). The SDK returns the
 * decoded board on the 200 and null on the 204, never a decode error and
 * never an empty board.
 */
class NoContentSuccessTest {

    private val sent = mutableListOf<String>()

    private fun clientAnswering(status: HttpStatusCode, body: String) = FizzyClient {
        accessToken("test-token")
        baseUrl = "https://fizzy.do"
        engine = MockEngine { request ->
            sent += (request.body as TextContent).text
            if (body.isEmpty()) respond("", status) else respond(body, status, headersOf(HttpHeaders.ContentType, "application/json"))
        }
        enableRetry = false
    }

    @Test
    fun updateBoardReturnsTheDecodedBoardOn200() = runTest {
        val client = clientAnswering(
            HttpStatusCode.OK,
            """{"id": "42", "name": "Renamed", "all_access": false, "created_at": "2026-01-01T00:00:00Z", "url": "https://fizzy.do/999/boards/42"}""",
        )
        val board: Board? = client.forAccount("999").boards.update("42", UpdateBoardBody(name = "Renamed"))
        assertNotNull(board)
        assertEquals("42", board.id)
        assertEquals("Renamed", board.name)
        assertEquals(listOf("""{"name":"Renamed"}"""), sent)
        client.close()
    }

    @Test
    fun updateBoardReturnsNullOn204WithAnEmptyBody() = runTest {
        val client = clientAnswering(HttpStatusCode.NoContent, "")
        val board = client.forAccount("999").boards.update(
            "42",
            UpdateBoardBody(allAccess = false, userIds = listOf("7")),
        )
        assertNull(board)
        assertEquals(listOf("""{"all_access":false,"user_ids":["7"]}"""), sent)
        client.close()
    }

    @Test
    fun aFakeAnswersTheBodilessSuccessWithNull() = runTest {
        val boards: BoardsApi = object : BoardsApi {
            override suspend fun update(boardId: String, body: UpdateBoardBody, requestOptions: RequestOptions): Board? = null
        }
        assertNull(boards.update("42", UpdateBoardBody(allAccess = false)))
    }

    @Test
    fun updateBoardStillFailsOnAnEmpty200() = runTest {
        // Only the 204 is a bodiless success: an empty 200 is a malformed body.
        val client = clientAnswering(HttpStatusCode.OK, "")
        assertFailsWith<FizzyException> { client.forAccount("999").boards.update("42", UpdateBoardBody(name = "Renamed")) }
        client.close()
    }
}
