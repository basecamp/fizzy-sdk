// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedCard
import FizzySharedCardRef
import FizzySharedCardStatus
import FizzySharedColumn
import FizzySharedStep
import FizzySharedUser

public struct ListActivitiesCardOptions: Sendable {
    public var creatorIds: [String]?
    public var boardIds: [String]?
    public var maxItems: Int?

    public init(creatorIds: [String]? = nil, boardIds: [String]? = nil, maxItems: Int? = nil) {
        self.creatorIds = creatorIds
        self.boardIds = boardIds
        self.maxItems = maxItems
    }
}

public struct ListActivitiesPageCardOptions: Sendable {
    public var creatorIds: [String]?
    public var boardIds: [String]?

    public init(creatorIds: [String]? = nil, boardIds: [String]? = nil) {
        self.creatorIds = creatorIds
        self.boardIds = boardIds
    }
}

public struct ListCardOptions: Sendable {
    public var boardIds: [String]?
    public var tagIds: [String]?
    public var assigneeIds: [String]?
    public var creatorIds: [String]?
    public var closerIds: [String]?
    public var cardIds: [String]?
    public var columnIds: [String]?
    public var indexedBy: String?
    public var sortedBy: String?
    public var assignmentStatus: String?
    public var creation: String?
    public var closure: String?
    public var terms: [String]?
    public var maxItems: Int?

    public init(
        boardIds: [String]? = nil,
        tagIds: [String]? = nil,
        assigneeIds: [String]? = nil,
        creatorIds: [String]? = nil,
        closerIds: [String]? = nil,
        cardIds: [String]? = nil,
        columnIds: [String]? = nil,
        indexedBy: String? = nil,
        sortedBy: String? = nil,
        assignmentStatus: String? = nil,
        creation: String? = nil,
        closure: String? = nil,
        terms: [String]? = nil,
        maxItems: Int? = nil
    ) {
        self.boardIds = boardIds
        self.tagIds = tagIds
        self.assigneeIds = assigneeIds
        self.creatorIds = creatorIds
        self.closerIds = closerIds
        self.cardIds = cardIds
        self.columnIds = columnIds
        self.indexedBy = indexedBy
        self.sortedBy = sortedBy
        self.assignmentStatus = assignmentStatus
        self.creation = creation
        self.closure = closure
        self.terms = terms
        self.maxItems = maxItems
    }
}

public struct ListPageCardOptions: Sendable {
    public var boardIds: [String]?
    public var tagIds: [String]?
    public var assigneeIds: [String]?
    public var creatorIds: [String]?
    public var closerIds: [String]?
    public var cardIds: [String]?
    public var columnIds: [String]?
    public var indexedBy: String?
    public var sortedBy: String?
    public var assignmentStatus: String?
    public var creation: String?
    public var closure: String?
    public var terms: [String]?

    public init(
        boardIds: [String]? = nil,
        tagIds: [String]? = nil,
        assigneeIds: [String]? = nil,
        creatorIds: [String]? = nil,
        closerIds: [String]? = nil,
        cardIds: [String]? = nil,
        columnIds: [String]? = nil,
        indexedBy: String? = nil,
        sortedBy: String? = nil,
        assignmentStatus: String? = nil,
        creation: String? = nil,
        closure: String? = nil,
        terms: [String]? = nil
    ) {
        self.boardIds = boardIds
        self.tagIds = tagIds
        self.assigneeIds = assigneeIds
        self.creatorIds = creatorIds
        self.closerIds = closerIds
        self.cardIds = cardIds
        self.columnIds = columnIds
        self.indexedBy = indexedBy
        self.sortedBy = sortedBy
        self.assignmentStatus = assignmentStatus
        self.creation = creation
        self.closure = closure
        self.terms = terms
    }
}

public struct ListClosedCardsCardOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}

public struct ListColumnCardsCardOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}

public struct ListPostponedCardsCardOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}

public struct ListStreamCardsCardOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}

public struct SearchCardOptions: Sendable {
    public var maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}


/// The `CardsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any CardsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.cards` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol CardsServiceProtocol: Sendable {
    func assign(accountId: String, cardNumber: Int, req: AssignCardRequest, requestOptions: RequestOptions) async throws
    func close(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func create(accountId: String, req: CreateCardRequest, requestOptions: RequestOptions) async throws -> Card
    func delete(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func deleteImage(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func get(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws -> Card
    func gold(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func listActivities(accountId: String, options: ListActivitiesCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Activity>
    func listActivitiesPage(accountId: String, options: ListActivitiesPageCardOptions?, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Activity>
    func list(accountId: String, options: ListCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card>
    func listPage(accountId: String, options: ListPageCardOptions?, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card>
    func listClosedCards(accountId: String, boardId: String, options: ListClosedCardsCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card>
    func listClosedCardsPage(accountId: String, boardId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card>
    func listColumnCards(accountId: String, boardId: String, columnId: String, options: ListColumnCardsCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card>
    func listColumnCardsPage(accountId: String, boardId: String, columnId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card>
    func listPostponedCards(accountId: String, boardId: String, options: ListPostponedCardsCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card>
    func listPostponedCardsPage(accountId: String, boardId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card>
    func listStreamCards(accountId: String, boardId: String, options: ListStreamCardsCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card>
    func listStreamCardsPage(accountId: String, boardId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card>
    func move(accountId: String, cardNumber: Int, req: MoveCardRequest, requestOptions: RequestOptions) async throws -> Card
    func pin(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func postpone(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func publishCard(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func reopen(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func search(accountId: String, q: String, options: SearchCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card>
    func searchPage(accountId: String, q: String?, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card>
    func selfAssign(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func tag(accountId: String, cardNumber: Int, req: TagCardRequest, requestOptions: RequestOptions) async throws
    func triage(accountId: String, cardNumber: Int, req: TriageCardRequest, requestOptions: RequestOptions) async throws
    func untriage(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func ungold(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func unpin(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func unwatch(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func update(accountId: String, cardNumber: Int, req: UpdateCardRequest, requestOptions: RequestOptions) async throws -> Card
    func watch(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
}

extension CardsServiceProtocol {
    public func assign(accountId: String, cardNumber: Int, req: AssignCardRequest) async throws {
        try await assign(accountId: accountId, cardNumber: cardNumber, req: req, requestOptions: .init())
    }
    public func close(accountId: String, cardNumber: Int) async throws {
        try await close(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func create(accountId: String, req: CreateCardRequest) async throws -> Card {
        return try await create(accountId: accountId, req: req, requestOptions: .init())
    }
    public func delete(accountId: String, cardNumber: Int) async throws {
        try await delete(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func deleteImage(accountId: String, cardNumber: Int) async throws {
        try await deleteImage(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func get(accountId: String, cardNumber: Int) async throws -> Card {
        return try await get(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func gold(accountId: String, cardNumber: Int) async throws {
        try await gold(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func listActivities(accountId: String) async throws -> ListResult<Activity> {
        return try await listActivities(accountId: accountId, options: nil, requestOptions: .init())
    }
    public func listActivities(accountId: String, options: ListActivitiesCardOptions?) async throws -> ListResult<Activity> {
        return try await listActivities(accountId: accountId, options: options, requestOptions: .init())
    }
    public func listActivities(accountId: String, requestOptions: RequestOptions) async throws -> ListResult<Activity> {
        return try await listActivities(accountId: accountId, options: nil, requestOptions: requestOptions)
    }
    public func listActivitiesPage(accountId: String) async throws -> Page<Activity> {
        return try await listActivitiesPage(accountId: accountId, options: nil, continuation: nil, requestOptions: .init())
    }
    public func listActivitiesPage(accountId: String, options: ListActivitiesPageCardOptions?) async throws -> Page<Activity> {
        return try await listActivitiesPage(accountId: accountId, options: options, continuation: nil, requestOptions: .init())
    }
    public func listActivitiesPage(accountId: String, continuation: String?) async throws -> Page<Activity> {
        return try await listActivitiesPage(accountId: accountId, options: nil, continuation: continuation, requestOptions: .init())
    }
    public func listActivitiesPage(accountId: String, options: ListActivitiesPageCardOptions?, continuation: String?) async throws -> Page<Activity> {
        return try await listActivitiesPage(accountId: accountId, options: options, continuation: continuation, requestOptions: .init())
    }
    public func listActivitiesPage(accountId: String, requestOptions: RequestOptions) async throws -> Page<Activity> {
        return try await listActivitiesPage(accountId: accountId, options: nil, continuation: nil, requestOptions: requestOptions)
    }
    public func listActivitiesPage(accountId: String, options: ListActivitiesPageCardOptions?, requestOptions: RequestOptions) async throws -> Page<Activity> {
        return try await listActivitiesPage(accountId: accountId, options: options, continuation: nil, requestOptions: requestOptions)
    }
    public func listActivitiesPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Activity> {
        return try await listActivitiesPage(accountId: accountId, options: nil, continuation: continuation, requestOptions: requestOptions)
    }
    public func list(accountId: String) async throws -> ListResult<Card> {
        return try await list(accountId: accountId, options: nil, requestOptions: .init())
    }
    public func list(accountId: String, options: ListCardOptions?) async throws -> ListResult<Card> {
        return try await list(accountId: accountId, options: options, requestOptions: .init())
    }
    public func list(accountId: String, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        return try await list(accountId: accountId, options: nil, requestOptions: requestOptions)
    }
    public func listPage(accountId: String) async throws -> Page<Card> {
        return try await listPage(accountId: accountId, options: nil, continuation: nil, requestOptions: .init())
    }
    public func listPage(accountId: String, options: ListPageCardOptions?) async throws -> Page<Card> {
        return try await listPage(accountId: accountId, options: options, continuation: nil, requestOptions: .init())
    }
    public func listPage(accountId: String, continuation: String?) async throws -> Page<Card> {
        return try await listPage(accountId: accountId, options: nil, continuation: continuation, requestOptions: .init())
    }
    public func listPage(accountId: String, options: ListPageCardOptions?, continuation: String?) async throws -> Page<Card> {
        return try await listPage(accountId: accountId, options: options, continuation: continuation, requestOptions: .init())
    }
    public func listPage(accountId: String, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await listPage(accountId: accountId, options: nil, continuation: nil, requestOptions: requestOptions)
    }
    public func listPage(accountId: String, options: ListPageCardOptions?, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await listPage(accountId: accountId, options: options, continuation: nil, requestOptions: requestOptions)
    }
    public func listPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await listPage(accountId: accountId, options: nil, continuation: continuation, requestOptions: requestOptions)
    }
    public func listClosedCards(accountId: String, boardId: String) async throws -> ListResult<Card> {
        return try await listClosedCards(accountId: accountId, boardId: boardId, options: nil, requestOptions: .init())
    }
    public func listClosedCards(accountId: String, boardId: String, options: ListClosedCardsCardOptions?) async throws -> ListResult<Card> {
        return try await listClosedCards(accountId: accountId, boardId: boardId, options: options, requestOptions: .init())
    }
    public func listClosedCards(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        return try await listClosedCards(accountId: accountId, boardId: boardId, options: nil, requestOptions: requestOptions)
    }
    public func listClosedCardsPage(accountId: String, boardId: String) async throws -> Page<Card> {
        return try await listClosedCardsPage(accountId: accountId, boardId: boardId, continuation: nil, requestOptions: .init())
    }
    public func listClosedCardsPage(accountId: String, boardId: String, continuation: String?) async throws -> Page<Card> {
        return try await listClosedCardsPage(accountId: accountId, boardId: boardId, continuation: continuation, requestOptions: .init())
    }
    public func listClosedCardsPage(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await listClosedCardsPage(accountId: accountId, boardId: boardId, continuation: nil, requestOptions: requestOptions)
    }
    public func listColumnCards(accountId: String, boardId: String, columnId: String) async throws -> ListResult<Card> {
        return try await listColumnCards(accountId: accountId, boardId: boardId, columnId: columnId, options: nil, requestOptions: .init())
    }
    public func listColumnCards(accountId: String, boardId: String, columnId: String, options: ListColumnCardsCardOptions?) async throws -> ListResult<Card> {
        return try await listColumnCards(accountId: accountId, boardId: boardId, columnId: columnId, options: options, requestOptions: .init())
    }
    public func listColumnCards(accountId: String, boardId: String, columnId: String, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        return try await listColumnCards(accountId: accountId, boardId: boardId, columnId: columnId, options: nil, requestOptions: requestOptions)
    }
    public func listColumnCardsPage(accountId: String, boardId: String, columnId: String) async throws -> Page<Card> {
        return try await listColumnCardsPage(accountId: accountId, boardId: boardId, columnId: columnId, continuation: nil, requestOptions: .init())
    }
    public func listColumnCardsPage(accountId: String, boardId: String, columnId: String, continuation: String?) async throws -> Page<Card> {
        return try await listColumnCardsPage(accountId: accountId, boardId: boardId, columnId: columnId, continuation: continuation, requestOptions: .init())
    }
    public func listColumnCardsPage(accountId: String, boardId: String, columnId: String, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await listColumnCardsPage(accountId: accountId, boardId: boardId, columnId: columnId, continuation: nil, requestOptions: requestOptions)
    }
    public func listPostponedCards(accountId: String, boardId: String) async throws -> ListResult<Card> {
        return try await listPostponedCards(accountId: accountId, boardId: boardId, options: nil, requestOptions: .init())
    }
    public func listPostponedCards(accountId: String, boardId: String, options: ListPostponedCardsCardOptions?) async throws -> ListResult<Card> {
        return try await listPostponedCards(accountId: accountId, boardId: boardId, options: options, requestOptions: .init())
    }
    public func listPostponedCards(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        return try await listPostponedCards(accountId: accountId, boardId: boardId, options: nil, requestOptions: requestOptions)
    }
    public func listPostponedCardsPage(accountId: String, boardId: String) async throws -> Page<Card> {
        return try await listPostponedCardsPage(accountId: accountId, boardId: boardId, continuation: nil, requestOptions: .init())
    }
    public func listPostponedCardsPage(accountId: String, boardId: String, continuation: String?) async throws -> Page<Card> {
        return try await listPostponedCardsPage(accountId: accountId, boardId: boardId, continuation: continuation, requestOptions: .init())
    }
    public func listPostponedCardsPage(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await listPostponedCardsPage(accountId: accountId, boardId: boardId, continuation: nil, requestOptions: requestOptions)
    }
    public func listStreamCards(accountId: String, boardId: String) async throws -> ListResult<Card> {
        return try await listStreamCards(accountId: accountId, boardId: boardId, options: nil, requestOptions: .init())
    }
    public func listStreamCards(accountId: String, boardId: String, options: ListStreamCardsCardOptions?) async throws -> ListResult<Card> {
        return try await listStreamCards(accountId: accountId, boardId: boardId, options: options, requestOptions: .init())
    }
    public func listStreamCards(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        return try await listStreamCards(accountId: accountId, boardId: boardId, options: nil, requestOptions: requestOptions)
    }
    public func listStreamCardsPage(accountId: String, boardId: String) async throws -> Page<Card> {
        return try await listStreamCardsPage(accountId: accountId, boardId: boardId, continuation: nil, requestOptions: .init())
    }
    public func listStreamCardsPage(accountId: String, boardId: String, continuation: String?) async throws -> Page<Card> {
        return try await listStreamCardsPage(accountId: accountId, boardId: boardId, continuation: continuation, requestOptions: .init())
    }
    public func listStreamCardsPage(accountId: String, boardId: String, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await listStreamCardsPage(accountId: accountId, boardId: boardId, continuation: nil, requestOptions: requestOptions)
    }
    public func move(accountId: String, cardNumber: Int, req: MoveCardRequest) async throws -> Card {
        return try await move(accountId: accountId, cardNumber: cardNumber, req: req, requestOptions: .init())
    }
    public func pin(accountId: String, cardNumber: Int) async throws {
        try await pin(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func postpone(accountId: String, cardNumber: Int) async throws {
        try await postpone(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func publishCard(accountId: String, cardNumber: Int) async throws {
        try await publishCard(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func reopen(accountId: String, cardNumber: Int) async throws {
        try await reopen(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func search(accountId: String, q: String) async throws -> ListResult<Card> {
        return try await search(accountId: accountId, q: q, options: nil, requestOptions: .init())
    }
    public func search(accountId: String, q: String, options: SearchCardOptions?) async throws -> ListResult<Card> {
        return try await search(accountId: accountId, q: q, options: options, requestOptions: .init())
    }
    public func search(accountId: String, q: String, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        return try await search(accountId: accountId, q: q, options: nil, requestOptions: requestOptions)
    }
    public func searchPage(accountId: String) async throws -> Page<Card> {
        return try await searchPage(accountId: accountId, q: nil, continuation: nil, requestOptions: .init())
    }
    public func searchPage(accountId: String, q: String?) async throws -> Page<Card> {
        return try await searchPage(accountId: accountId, q: q, continuation: nil, requestOptions: .init())
    }
    public func searchPage(accountId: String, continuation: String?) async throws -> Page<Card> {
        return try await searchPage(accountId: accountId, q: nil, continuation: continuation, requestOptions: .init())
    }
    public func searchPage(accountId: String, q: String?, continuation: String?) async throws -> Page<Card> {
        return try await searchPage(accountId: accountId, q: q, continuation: continuation, requestOptions: .init())
    }
    public func searchPage(accountId: String, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await searchPage(accountId: accountId, q: nil, continuation: nil, requestOptions: requestOptions)
    }
    public func searchPage(accountId: String, q: String?, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await searchPage(accountId: accountId, q: q, continuation: nil, requestOptions: requestOptions)
    }
    public func searchPage(accountId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card> {
        return try await searchPage(accountId: accountId, q: nil, continuation: continuation, requestOptions: requestOptions)
    }
    public func selfAssign(accountId: String, cardNumber: Int) async throws {
        try await selfAssign(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func tag(accountId: String, cardNumber: Int, req: TagCardRequest) async throws {
        try await tag(accountId: accountId, cardNumber: cardNumber, req: req, requestOptions: .init())
    }
    public func triage(accountId: String, cardNumber: Int, req: TriageCardRequest) async throws {
        try await triage(accountId: accountId, cardNumber: cardNumber, req: req, requestOptions: .init())
    }
    public func untriage(accountId: String, cardNumber: Int) async throws {
        try await untriage(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func ungold(accountId: String, cardNumber: Int) async throws {
        try await ungold(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func unpin(accountId: String, cardNumber: Int) async throws {
        try await unpin(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func unwatch(accountId: String, cardNumber: Int) async throws {
        try await unwatch(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func update(accountId: String, cardNumber: Int, req: UpdateCardRequest) async throws -> Card {
        return try await update(accountId: accountId, cardNumber: cardNumber, req: req, requestOptions: .init())
    }
    public func watch(accountId: String, cardNumber: Int) async throws {
        try await watch(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
}

extension CardsServiceProtocol where Self: FizzyFake {
    public func assign(accountId: String, cardNumber: Int, req: AssignCardRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "assign", requirement: "assign(accountId:cardNumber:req:requestOptions:)")
    }
    public func close(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "close", requirement: "close(accountId:cardNumber:requestOptions:)")
    }
    public func create(accountId: String, req: CreateCardRequest, requestOptions: RequestOptions) async throws -> Card {
        throw NotFakedError(service: "CardsService", method: "create", requirement: "create(accountId:req:requestOptions:)")
    }
    public func delete(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "delete", requirement: "delete(accountId:cardNumber:requestOptions:)")
    }
    public func deleteImage(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "deleteImage", requirement: "deleteImage(accountId:cardNumber:requestOptions:)")
    }
    public func get(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws -> Card {
        throw NotFakedError(service: "CardsService", method: "get", requirement: "get(accountId:cardNumber:requestOptions:)")
    }
    public func gold(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "gold", requirement: "gold(accountId:cardNumber:requestOptions:)")
    }
    public func listActivities(accountId: String, options: ListActivitiesCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Activity> {
        throw NotFakedError(service: "CardsService", method: "listActivities", requirement: "listActivities(accountId:options:requestOptions:)")
    }
    public func listActivitiesPage(accountId: String, options: ListActivitiesPageCardOptions?, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Activity> {
        throw NotFakedError(service: "CardsService", method: "listActivitiesPage", requirement: "listActivitiesPage(accountId:options:continuation:requestOptions:)")
    }
    public func list(accountId: String, options: ListCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        throw NotFakedError(service: "CardsService", method: "list", requirement: "list(accountId:options:requestOptions:)")
    }
    public func listPage(accountId: String, options: ListPageCardOptions?, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card> {
        throw NotFakedError(service: "CardsService", method: "listPage", requirement: "listPage(accountId:options:continuation:requestOptions:)")
    }
    public func listClosedCards(accountId: String, boardId: String, options: ListClosedCardsCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        throw NotFakedError(service: "CardsService", method: "listClosedCards", requirement: "listClosedCards(accountId:boardId:options:requestOptions:)")
    }
    public func listClosedCardsPage(accountId: String, boardId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card> {
        throw NotFakedError(service: "CardsService", method: "listClosedCardsPage", requirement: "listClosedCardsPage(accountId:boardId:continuation:requestOptions:)")
    }
    public func listColumnCards(accountId: String, boardId: String, columnId: String, options: ListColumnCardsCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        throw NotFakedError(service: "CardsService", method: "listColumnCards", requirement: "listColumnCards(accountId:boardId:columnId:options:requestOptions:)")
    }
    public func listColumnCardsPage(accountId: String, boardId: String, columnId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card> {
        throw NotFakedError(service: "CardsService", method: "listColumnCardsPage", requirement: "listColumnCardsPage(accountId:boardId:columnId:continuation:requestOptions:)")
    }
    public func listPostponedCards(accountId: String, boardId: String, options: ListPostponedCardsCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        throw NotFakedError(service: "CardsService", method: "listPostponedCards", requirement: "listPostponedCards(accountId:boardId:options:requestOptions:)")
    }
    public func listPostponedCardsPage(accountId: String, boardId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card> {
        throw NotFakedError(service: "CardsService", method: "listPostponedCardsPage", requirement: "listPostponedCardsPage(accountId:boardId:continuation:requestOptions:)")
    }
    public func listStreamCards(accountId: String, boardId: String, options: ListStreamCardsCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        throw NotFakedError(service: "CardsService", method: "listStreamCards", requirement: "listStreamCards(accountId:boardId:options:requestOptions:)")
    }
    public func listStreamCardsPage(accountId: String, boardId: String, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card> {
        throw NotFakedError(service: "CardsService", method: "listStreamCardsPage", requirement: "listStreamCardsPage(accountId:boardId:continuation:requestOptions:)")
    }
    public func move(accountId: String, cardNumber: Int, req: MoveCardRequest, requestOptions: RequestOptions) async throws -> Card {
        throw NotFakedError(service: "CardsService", method: "move", requirement: "move(accountId:cardNumber:req:requestOptions:)")
    }
    public func pin(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "pin", requirement: "pin(accountId:cardNumber:requestOptions:)")
    }
    public func postpone(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "postpone", requirement: "postpone(accountId:cardNumber:requestOptions:)")
    }
    public func publishCard(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "publishCard", requirement: "publishCard(accountId:cardNumber:requestOptions:)")
    }
    public func reopen(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "reopen", requirement: "reopen(accountId:cardNumber:requestOptions:)")
    }
    public func search(accountId: String, q: String, options: SearchCardOptions?, requestOptions: RequestOptions) async throws -> ListResult<Card> {
        throw NotFakedError(service: "CardsService", method: "search", requirement: "search(accountId:q:options:requestOptions:)")
    }
    public func searchPage(accountId: String, q: String?, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Card> {
        throw NotFakedError(service: "CardsService", method: "searchPage", requirement: "searchPage(accountId:q:continuation:requestOptions:)")
    }
    public func selfAssign(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "selfAssign", requirement: "selfAssign(accountId:cardNumber:requestOptions:)")
    }
    public func tag(accountId: String, cardNumber: Int, req: TagCardRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "tag", requirement: "tag(accountId:cardNumber:req:requestOptions:)")
    }
    public func triage(accountId: String, cardNumber: Int, req: TriageCardRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "triage", requirement: "triage(accountId:cardNumber:req:requestOptions:)")
    }
    public func untriage(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "untriage", requirement: "untriage(accountId:cardNumber:requestOptions:)")
    }
    public func ungold(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "ungold", requirement: "ungold(accountId:cardNumber:requestOptions:)")
    }
    public func unpin(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "unpin", requirement: "unpin(accountId:cardNumber:requestOptions:)")
    }
    public func unwatch(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "unwatch", requirement: "unwatch(accountId:cardNumber:requestOptions:)")
    }
    public func update(accountId: String, cardNumber: Int, req: UpdateCardRequest, requestOptions: RequestOptions) async throws -> Card {
        throw NotFakedError(service: "CardsService", method: "update", requirement: "update(accountId:cardNumber:req:requestOptions:)")
    }
    public func watch(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "CardsService", method: "watch", requirement: "watch(accountId:cardNumber:requestOptions:)")
    }
}

public final class CardsService: BaseService, @unchecked Sendable {
    public func assign(accountId: String, cardNumber: Int, req: AssignCardRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "AssignCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/assignments.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "AssignCard"),
            requestOptions: requestOptions
        )
    }

    public func close(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "CloseCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/closure.json",
            retryConfig: Metadata.retryConfig(for: "CloseCard"),
            requestOptions: requestOptions
        )
    }

    public func create(accountId: String, req: CreateCardRequest, requestOptions: RequestOptions = .init()) async throws -> Card {
        return try await request(
            OperationInfo(service: "Cards", operation: "CreateCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateCard"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "DeleteCard", resourceType: "card", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))",
            retryConfig: Metadata.retryConfig(for: "DeleteCard"),
            requestOptions: requestOptions
        )
    }

    public func deleteImage(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "DeleteCardImage", resourceType: "card_image", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/image.json",
            retryConfig: Metadata.retryConfig(for: "DeleteCardImage"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws -> Card {
        return try await request(
            OperationInfo(service: "Cards", operation: "GetCard", resourceType: "card", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))",
            retryConfig: Metadata.retryConfig(for: "GetCard"),
            requestOptions: requestOptions
        )
    }

    public func gold(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "GoldCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/goldness.json",
            retryConfig: Metadata.retryConfig(for: "GoldCard"),
            requestOptions: requestOptions
        )
    }

    public func listActivities(accountId: String, options: ListActivitiesCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Activity> {
        var queryItems: [URLQueryItem] = []
        if let creatorIds = options?.creatorIds {
            for value in creatorIds {
                queryItems.append(URLQueryItem(name: "creator_ids[]", value: String(value)))
            }
        }
        if let boardIds = options?.boardIds {
            for value in boardIds {
                queryItems.append(URLQueryItem(name: "board_ids[]", value: String(value)))
            }
        }
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListActivities", resourceType: "activity", isMutation: false),
            path: "/\(pathParam(accountId))/activities.json",
            queryItems: queryItems.isEmpty ? nil : queryItems,
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListActivities"),
            requestOptions: requestOptions
        )
    }

    /// Reads one page of `listActivities` in exactly one request (see
    /// "Single-page reads" in the README). Pass a returned `next` as
    /// `continuation` to read the page after it; nil or an empty string reads
    /// the first page. When `continuation` is set it is fetched verbatim and the
    /// filters (query parameters) passed here are ignored: the continuation
    /// carries the query of the read it continues.
    /// The path parameters are never ignored: a continuation whose path is not
    /// the one these path parameters build, or that is not an absolute URL on
    /// the configured base URL's origin, fails with `FizzyError.usage` before
    /// any request is sent.
    public func listActivitiesPage(accountId: String, options: ListActivitiesPageCardOptions? = nil, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Activity> {
        var queryItems: [URLQueryItem] = []
        if let creatorIds = options?.creatorIds {
            for value in creatorIds {
                queryItems.append(URLQueryItem(name: "creator_ids[]", value: String(value)))
            }
        }
        if let boardIds = options?.boardIds {
            for value in boardIds {
                queryItems.append(URLQueryItem(name: "board_ids[]", value: String(value)))
            }
        }
        return try await requestPage(
            OperationInfo(service: "Cards", operation: "ListActivities", resourceType: "activity", isMutation: false),
            path: "/\(pathParam(accountId))/activities.json",
            queryItems: queryItems.isEmpty ? nil : queryItems,
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListActivities"),
            requestOptions: requestOptions
        )
    }

    public func list(accountId: String, options: ListCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        var queryItems: [URLQueryItem] = []
        if let boardIds = options?.boardIds {
            for value in boardIds {
                queryItems.append(URLQueryItem(name: "board_ids[]", value: String(value)))
            }
        }
        if let tagIds = options?.tagIds {
            for value in tagIds {
                queryItems.append(URLQueryItem(name: "tag_ids[]", value: String(value)))
            }
        }
        if let assigneeIds = options?.assigneeIds {
            for value in assigneeIds {
                queryItems.append(URLQueryItem(name: "assignee_ids[]", value: String(value)))
            }
        }
        if let creatorIds = options?.creatorIds {
            for value in creatorIds {
                queryItems.append(URLQueryItem(name: "creator_ids[]", value: String(value)))
            }
        }
        if let closerIds = options?.closerIds {
            for value in closerIds {
                queryItems.append(URLQueryItem(name: "closer_ids[]", value: String(value)))
            }
        }
        if let cardIds = options?.cardIds {
            for value in cardIds {
                queryItems.append(URLQueryItem(name: "card_ids[]", value: String(value)))
            }
        }
        if let columnIds = options?.columnIds {
            for value in columnIds {
                queryItems.append(URLQueryItem(name: "column_ids[]", value: String(value)))
            }
        }
        if let indexedBy = options?.indexedBy {
            queryItems.append(URLQueryItem(name: "indexed_by", value: indexedBy))
        }
        if let sortedBy = options?.sortedBy {
            queryItems.append(URLQueryItem(name: "sorted_by", value: sortedBy))
        }
        if let assignmentStatus = options?.assignmentStatus {
            queryItems.append(URLQueryItem(name: "assignment_status", value: assignmentStatus))
        }
        if let creation = options?.creation {
            queryItems.append(URLQueryItem(name: "creation", value: creation))
        }
        if let closure = options?.closure {
            queryItems.append(URLQueryItem(name: "closure", value: closure))
        }
        if let terms = options?.terms {
            for value in terms {
                queryItems.append(URLQueryItem(name: "terms[]", value: String(value)))
            }
        }
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListCards", resourceType: "card", isMutation: false),
            path: "/\(pathParam(accountId))/cards.json",
            queryItems: queryItems.isEmpty ? nil : queryItems,
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListCards"),
            requestOptions: requestOptions
        )
    }

    /// Reads one page of `list` in exactly one request (see
    /// "Single-page reads" in the README). Pass a returned `next` as
    /// `continuation` to read the page after it; nil or an empty string reads
    /// the first page. When `continuation` is set it is fetched verbatim and the
    /// filters (query parameters) passed here are ignored: the continuation
    /// carries the query of the read it continues.
    /// The path parameters are never ignored: a continuation whose path is not
    /// the one these path parameters build, or that is not an absolute URL on
    /// the configured base URL's origin, fails with `FizzyError.usage` before
    /// any request is sent.
    public func listPage(accountId: String, options: ListPageCardOptions? = nil, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Card> {
        var queryItems: [URLQueryItem] = []
        if let boardIds = options?.boardIds {
            for value in boardIds {
                queryItems.append(URLQueryItem(name: "board_ids[]", value: String(value)))
            }
        }
        if let tagIds = options?.tagIds {
            for value in tagIds {
                queryItems.append(URLQueryItem(name: "tag_ids[]", value: String(value)))
            }
        }
        if let assigneeIds = options?.assigneeIds {
            for value in assigneeIds {
                queryItems.append(URLQueryItem(name: "assignee_ids[]", value: String(value)))
            }
        }
        if let creatorIds = options?.creatorIds {
            for value in creatorIds {
                queryItems.append(URLQueryItem(name: "creator_ids[]", value: String(value)))
            }
        }
        if let closerIds = options?.closerIds {
            for value in closerIds {
                queryItems.append(URLQueryItem(name: "closer_ids[]", value: String(value)))
            }
        }
        if let cardIds = options?.cardIds {
            for value in cardIds {
                queryItems.append(URLQueryItem(name: "card_ids[]", value: String(value)))
            }
        }
        if let columnIds = options?.columnIds {
            for value in columnIds {
                queryItems.append(URLQueryItem(name: "column_ids[]", value: String(value)))
            }
        }
        if let indexedBy = options?.indexedBy {
            queryItems.append(URLQueryItem(name: "indexed_by", value: indexedBy))
        }
        if let sortedBy = options?.sortedBy {
            queryItems.append(URLQueryItem(name: "sorted_by", value: sortedBy))
        }
        if let assignmentStatus = options?.assignmentStatus {
            queryItems.append(URLQueryItem(name: "assignment_status", value: assignmentStatus))
        }
        if let creation = options?.creation {
            queryItems.append(URLQueryItem(name: "creation", value: creation))
        }
        if let closure = options?.closure {
            queryItems.append(URLQueryItem(name: "closure", value: closure))
        }
        if let terms = options?.terms {
            for value in terms {
                queryItems.append(URLQueryItem(name: "terms[]", value: String(value)))
            }
        }
        return try await requestPage(
            OperationInfo(service: "Cards", operation: "ListCards", resourceType: "card", isMutation: false),
            path: "/\(pathParam(accountId))/cards.json",
            queryItems: queryItems.isEmpty ? nil : queryItems,
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListCards"),
            requestOptions: requestOptions
        )
    }

    public func listClosedCards(accountId: String, boardId: String, options: ListClosedCardsCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListClosedCards", resourceType: "closed_card", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/closed.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListClosedCards"),
            requestOptions: requestOptions
        )
    }

    /// Reads one page of `listClosedCards` in exactly one request (see
    /// "Single-page reads" in the README). Pass a returned `next` as
    /// `continuation` to read the page after it; nil or an empty string reads
    /// the first page. When `continuation` is set it is fetched verbatim and the
    /// filters (query parameters) passed here are ignored: the continuation
    /// carries the query of the read it continues.
    /// The path parameters are never ignored: a continuation whose path is not
    /// the one these path parameters build, or that is not an absolute URL on
    /// the configured base URL's origin, fails with `FizzyError.usage` before
    /// any request is sent.
    public func listClosedCardsPage(accountId: String, boardId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Card> {
        return try await requestPage(
            OperationInfo(service: "Cards", operation: "ListClosedCards", resourceType: "closed_card", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/closed.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListClosedCards"),
            requestOptions: requestOptions
        )
    }

    public func listColumnCards(accountId: String, boardId: String, columnId: String, options: ListColumnCardsCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListColumnCards", resourceType: "column_card", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/\(pathParam(columnId))/cards.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListColumnCards"),
            requestOptions: requestOptions
        )
    }

    /// Reads one page of `listColumnCards` in exactly one request (see
    /// "Single-page reads" in the README). Pass a returned `next` as
    /// `continuation` to read the page after it; nil or an empty string reads
    /// the first page. When `continuation` is set it is fetched verbatim and the
    /// filters (query parameters) passed here are ignored: the continuation
    /// carries the query of the read it continues.
    /// The path parameters are never ignored: a continuation whose path is not
    /// the one these path parameters build, or that is not an absolute URL on
    /// the configured base URL's origin, fails with `FizzyError.usage` before
    /// any request is sent.
    public func listColumnCardsPage(accountId: String, boardId: String, columnId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Card> {
        return try await requestPage(
            OperationInfo(service: "Cards", operation: "ListColumnCards", resourceType: "column_card", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/\(pathParam(columnId))/cards.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListColumnCards"),
            requestOptions: requestOptions
        )
    }

    public func listPostponedCards(accountId: String, boardId: String, options: ListPostponedCardsCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListPostponedCards", resourceType: "postponed_card", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/not_now.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListPostponedCards"),
            requestOptions: requestOptions
        )
    }

    /// Reads one page of `listPostponedCards` in exactly one request (see
    /// "Single-page reads" in the README). Pass a returned `next` as
    /// `continuation` to read the page after it; nil or an empty string reads
    /// the first page. When `continuation` is set it is fetched verbatim and the
    /// filters (query parameters) passed here are ignored: the continuation
    /// carries the query of the read it continues.
    /// The path parameters are never ignored: a continuation whose path is not
    /// the one these path parameters build, or that is not an absolute URL on
    /// the configured base URL's origin, fails with `FizzyError.usage` before
    /// any request is sent.
    public func listPostponedCardsPage(accountId: String, boardId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Card> {
        return try await requestPage(
            OperationInfo(service: "Cards", operation: "ListPostponedCards", resourceType: "postponed_card", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/not_now.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListPostponedCards"),
            requestOptions: requestOptions
        )
    }

    public func listStreamCards(accountId: String, boardId: String, options: ListStreamCardsCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListStreamCards", resourceType: "stream_card", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/stream.json",
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "ListStreamCards"),
            requestOptions: requestOptions
        )
    }

    /// Reads one page of `listStreamCards` in exactly one request (see
    /// "Single-page reads" in the README). Pass a returned `next` as
    /// `continuation` to read the page after it; nil or an empty string reads
    /// the first page. When `continuation` is set it is fetched verbatim and the
    /// filters (query parameters) passed here are ignored: the continuation
    /// carries the query of the read it continues.
    /// The path parameters are never ignored: a continuation whose path is not
    /// the one these path parameters build, or that is not an absolute URL on
    /// the configured base URL's origin, fails with `FizzyError.usage` before
    /// any request is sent.
    public func listStreamCardsPage(accountId: String, boardId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Card> {
        return try await requestPage(
            OperationInfo(service: "Cards", operation: "ListStreamCards", resourceType: "stream_card", isMutation: false),
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/columns/stream.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListStreamCards"),
            requestOptions: requestOptions
        )
    }

    public func move(accountId: String, cardNumber: Int, req: MoveCardRequest, requestOptions: RequestOptions = .init()) async throws -> Card {
        return try await request(
            OperationInfo(service: "Cards", operation: "MoveCard", resourceType: "card", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/board.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "MoveCard"),
            requestOptions: requestOptions
        )
    }

    public func pin(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "PinCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/pin.json",
            retryConfig: Metadata.retryConfig(for: "PinCard"),
            requestOptions: requestOptions
        )
    }

    public func postpone(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "PostponeCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/not_now.json",
            retryConfig: Metadata.retryConfig(for: "PostponeCard"),
            requestOptions: requestOptions
        )
    }

    public func publishCard(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "PublishCard", resourceType: "resource", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/publish.json",
            retryConfig: Metadata.retryConfig(for: "PublishCard"),
            requestOptions: requestOptions
        )
    }

    public func reopen(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "ReopenCard", resourceType: "card", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/closure.json",
            retryConfig: Metadata.retryConfig(for: "ReopenCard"),
            requestOptions: requestOptions
        )
    }

    public func search(accountId: String, q: String, options: SearchCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        var queryItems: [URLQueryItem] = []
        queryItems.append(URLQueryItem(name: "q", value: q))
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "SearchCards", resourceType: "card", isMutation: false),
            path: "/\(pathParam(accountId))/search.json",
            queryItems: queryItems.isEmpty ? nil : queryItems,
            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },
            retryConfig: Metadata.retryConfig(for: "SearchCards"),
            requestOptions: requestOptions
        )
    }

    /// Reads one page of `search` in exactly one request (see
    /// "Single-page reads" in the README). Pass a returned `next` as
    /// `continuation` to read the page after it; nil or an empty string reads
    /// the first page. When `continuation` is set it is fetched verbatim and the
    /// filters (query parameters) passed here are ignored: the continuation
    /// carries the query of the read it continues.
    /// `q`, required by `search`, is needed only
    /// without a continuation: leaving it out of a first-page read fails
    /// with `FizzyError.usage` before any request is sent.
    /// The path parameters are never ignored: a continuation whose path is not
    /// the one these path parameters build, or that is not an absolute URL on
    /// the configured base URL's origin, fails with `FizzyError.usage` before
    /// any request is sent.
    public func searchPage(accountId: String, q: String? = nil, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Card> {
        var queryItems: [URLQueryItem] = []
        if let q {
            queryItems.append(URLQueryItem(name: "q", value: q))
        }
        return try await requestPage(
            OperationInfo(service: "Cards", operation: "SearchCards", resourceType: "card", isMutation: false),
            path: "/\(pathParam(accountId))/search.json",
            queryItems: queryItems.isEmpty ? nil : queryItems,
            requiredQueryParams: ["q"],
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "SearchCards"),
            requestOptions: requestOptions
        )
    }

    public func selfAssign(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "SelfAssignCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/self_assignment.json",
            retryConfig: Metadata.retryConfig(for: "SelfAssignCard"),
            requestOptions: requestOptions
        )
    }

    public func tag(accountId: String, cardNumber: Int, req: TagCardRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "TagCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/taggings.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "TagCard"),
            requestOptions: requestOptions
        )
    }

    public func triage(accountId: String, cardNumber: Int, req: TriageCardRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "TriageCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/triage.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "TriageCard"),
            requestOptions: requestOptions
        )
    }

    public func untriage(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "UnTriageCard", resourceType: "resource", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/triage.json",
            retryConfig: Metadata.retryConfig(for: "UnTriageCard"),
            requestOptions: requestOptions
        )
    }

    public func ungold(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "UngoldCard", resourceType: "resource", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/goldness.json",
            retryConfig: Metadata.retryConfig(for: "UngoldCard"),
            requestOptions: requestOptions
        )
    }

    public func unpin(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "UnpinCard", resourceType: "card", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/pin.json",
            retryConfig: Metadata.retryConfig(for: "UnpinCard"),
            requestOptions: requestOptions
        )
    }

    public func unwatch(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "UnwatchCard", resourceType: "card", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/watch.json",
            retryConfig: Metadata.retryConfig(for: "UnwatchCard"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, cardNumber: Int, req: UpdateCardRequest, requestOptions: RequestOptions = .init()) async throws -> Card {
        return try await request(
            OperationInfo(service: "Cards", operation: "UpdateCard", resourceType: "card", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateCard"),
            requestOptions: requestOptions
        )
    }

    public func watch(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "WatchCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/watch.json",
            retryConfig: Metadata.retryConfig(for: "WatchCard"),
            requestOptions: requestOptions
        )
    }
}

extension CardsService: CardsServiceProtocol {}
