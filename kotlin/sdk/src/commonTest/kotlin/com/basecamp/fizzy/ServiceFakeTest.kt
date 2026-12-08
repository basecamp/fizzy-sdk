package com.basecamp.fizzy

import com.basecamp.fizzy.generated.boards
import com.basecamp.fizzy.generated.cards
import com.basecamp.fizzy.generated.models.Board
import com.basecamp.fizzy.generated.models.Card
import com.basecamp.fizzy.generated.services.BoardsApi
import com.basecamp.fizzy.generated.services.CardsApi
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertSame
import kotlin.time.Duration
import kotlin.time.Instant

/** App code under test: depends on the interface, never on the class. */
private suspend fun boardName(boards: BoardsApi, boardId: String): String =
    boards.get(boardId).name

/**
 * Service test doubles (basecamp-sdk SPEC §18 "Service Test Doubles", ported
 * from basecamp-sdk's ServiceFakeTest): every generated service implements a
 * `<Name>Api` interface whose members throw until a fake overrides them.
 */
class ServiceFakeTest {

    private val board = Board(
        id = "1", name = "Test Board", allAccess = true,
        createdAt = Instant.parse("2026-01-01T00:00:00Z"), url = "https://fizzy.do/999/boards/1",
    )

    /** The fake an app test writes: the one method its test reaches. */
    private fun fakeBoards() = object : BoardsApi {
        override suspend fun get(boardId: String, requestOptions: RequestOptions) = board
    }

    @Test
    fun fakeAnswersTheMethodItOverrides() = runTest {
        assertEquals("Test Board", boardName(fakeBoards(), "1"))
    }

    @Test
    fun fakeThrowsNotImplementedForEveryOtherMethod() = runTest {
        val error = assertFailsWith<NotImplementedError> { fakeBoards().list() }
        assertEquals("BoardsApi.list is not faked: override it in your fake", error.message)
    }

    /** The interface declares the defaults, so every call form reaches the one override. */
    @Test
    fun callsLeavingDefaultsOutReachTheOverride() = runTest {
        val seen = mutableListOf<Int?>()
        val boards: BoardsApi = object : BoardsApi {
            override suspend fun list(options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Board> {
                seen += options?.maxItems
                return ListResult(emptyList(), ListMeta(truncated = false))
            }
        }
        boards.list()
        boards.list(PaginationOptions(maxItems = 2))
        boards.list(requestOptions = RequestOptions.Default)
        assertEquals(listOf(null, 2, null), seen)
    }

    /** A page sibling is a member too, so a fake can answer a page read. */
    @Test
    fun fakeAnswersAPageRead() = runTest {
        val searched = mutableListOf<Pair<String?, String?>>()
        val cards: CardsApi = object : CardsApi {
            override suspend fun searchPage(q: String?, continuation: String?, requestOptions: RequestOptions): Page<Card> {
                searched += q to continuation
                return Page(emptyList(), next = "https://fizzy.do/999/cards/search?page=2", totalCount = null)
            }
        }
        val first = cards.searchPage(q = "bug")
        cards.searchPage(continuation = first.next)
        assertEquals(listOf("bug" to null, null to "https://fizzy.do/999/cards/search?page=2"), searched)

        val error = assertFailsWith<NotImplementedError> { fakeBoards().listPage() }
        assertEquals("BoardsApi.listPage is not faked: override it in your fake", error.message)
    }

    /** The real services behind the interface type go to the wire. */
    @Test
    fun realServicesSatisfyTheInterfaces() = runTest {
        val paths = mutableListOf<String>()
        val client = FizzyClient(
            authStrategy = BearerAuth(StaticTokenProvider("test-token")),
            config = FizzyConfig(baseUrl = "https://fizzy.do", userAgent = "test/1.0", timeout = Duration.INFINITE),
            hooks = NoopHooks,
            engine = MockEngine { request ->
                paths += request.url.encodedPath
                respond(
                    content = """{"id":"1","name":"Test Board","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/boards/1"}""",
                    status = HttpStatusCode.OK,
                    headers = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString()),
                )
            },
            externalHttpClient = null,
        )
        val account = client.forAccount("999")

        assertEquals("Test Board", boardName(account.boards, "1"))
        assertEquals(listOf("/999/boards/1"), paths)

        // The accessor keeps returning the concrete class, which is the interface instance.
        val cards: CardsApi = account.cards
        assertSame(account.cards, cards)
        client.close()
    }
}
