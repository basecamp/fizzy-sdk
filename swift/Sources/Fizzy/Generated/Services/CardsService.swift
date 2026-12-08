// @generated from OpenAPI spec — do not edit directly
import Foundation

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


public final class CardsService: BaseService, @unchecked Sendable {
    public func assign(accountId: String, cardNumber: Int, req: AssignCardRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "AssignCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/assignments.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "AssignCard"),
            requestOptions: requestOptions
        )
    }

    public func close(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "CloseCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/closure.json",
            retryConfig: Metadata.retryConfig(for: "CloseCard"),
            requestOptions: requestOptions
        )
    }

    public func create(accountId: String, req: CreateCardRequest, requestOptions: RequestOptions = .init()) async throws -> Card {
        return try await request(
            OperationInfo(service: "Cards", operation: "CreateCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateCard"),
            requestOptions: requestOptions
        )
    }

    public func delete(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "DeleteCard", resourceType: "card", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/cards/\(cardNumber)",
            retryConfig: Metadata.retryConfig(for: "DeleteCard"),
            requestOptions: requestOptions
        )
    }

    public func deleteImage(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "DeleteCardImage", resourceType: "card_image", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/cards/\(cardNumber)/image.json",
            retryConfig: Metadata.retryConfig(for: "DeleteCardImage"),
            requestOptions: requestOptions
        )
    }

    public func get(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws -> Card {
        return try await request(
            OperationInfo(service: "Cards", operation: "GetCard", resourceType: "card", isMutation: false),
            method: "GET",
            path: "/\(accountId)/cards/\(cardNumber)",
            retryConfig: Metadata.retryConfig(for: "GetCard"),
            requestOptions: requestOptions
        )
    }

    public func gold(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "GoldCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/goldness.json",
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
            path: "/\(accountId)/activities.json",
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
            path: "/\(accountId)/activities.json",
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
            path: "/\(accountId)/cards.json",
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
            path: "/\(accountId)/cards.json",
            queryItems: queryItems.isEmpty ? nil : queryItems,
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListCards"),
            requestOptions: requestOptions
        )
    }

    public func listClosedCards(accountId: String, boardId: String, options: ListClosedCardsCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListClosedCards", resourceType: "closed_card", isMutation: false),
            path: "/\(accountId)/boards/\(boardId)/columns/closed.json",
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
            path: "/\(accountId)/boards/\(boardId)/columns/closed.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListClosedCards"),
            requestOptions: requestOptions
        )
    }

    public func listColumnCards(accountId: String, boardId: String, columnId: String, options: ListColumnCardsCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListColumnCards", resourceType: "column_card", isMutation: false),
            path: "/\(accountId)/boards/\(boardId)/columns/\(columnId)/cards.json",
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
            path: "/\(accountId)/boards/\(boardId)/columns/\(columnId)/cards.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListColumnCards"),
            requestOptions: requestOptions
        )
    }

    public func listPostponedCards(accountId: String, boardId: String, options: ListPostponedCardsCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListPostponedCards", resourceType: "postponed_card", isMutation: false),
            path: "/\(accountId)/boards/\(boardId)/columns/not_now.json",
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
            path: "/\(accountId)/boards/\(boardId)/columns/not_now.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListPostponedCards"),
            requestOptions: requestOptions
        )
    }

    public func listStreamCards(accountId: String, boardId: String, options: ListStreamCardsCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "ListStreamCards", resourceType: "stream_card", isMutation: false),
            path: "/\(accountId)/boards/\(boardId)/columns/stream.json",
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
            path: "/\(accountId)/boards/\(boardId)/columns/stream.json",
            continuation: continuation,
            retryConfig: Metadata.retryConfig(for: "ListStreamCards"),
            requestOptions: requestOptions
        )
    }

    public func move(accountId: String, cardNumber: Int, req: MoveCardRequest, requestOptions: RequestOptions = .init()) async throws -> Card {
        return try await request(
            OperationInfo(service: "Cards", operation: "MoveCard", resourceType: "card", isMutation: true),
            method: "PATCH",
            path: "/\(accountId)/cards/\(cardNumber)/board.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "MoveCard"),
            requestOptions: requestOptions
        )
    }

    public func pin(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "PinCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/pin.json",
            retryConfig: Metadata.retryConfig(for: "PinCard"),
            requestOptions: requestOptions
        )
    }

    public func postpone(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "PostponeCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/not_now.json",
            retryConfig: Metadata.retryConfig(for: "PostponeCard"),
            requestOptions: requestOptions
        )
    }

    public func publishCard(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "PublishCard", resourceType: "resource", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/publish.json",
            retryConfig: Metadata.retryConfig(for: "PublishCard"),
            requestOptions: requestOptions
        )
    }

    public func reopen(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "ReopenCard", resourceType: "card", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/cards/\(cardNumber)/closure.json",
            retryConfig: Metadata.retryConfig(for: "ReopenCard"),
            requestOptions: requestOptions
        )
    }

    public func search(accountId: String, q: String, options: SearchCardOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Card> {
        var queryItems: [URLQueryItem] = []
        queryItems.append(URLQueryItem(name: "q", value: q))
        return try await requestPaginated(
            OperationInfo(service: "Cards", operation: "SearchCards", resourceType: "card", isMutation: false),
            path: "/\(accountId)/search.json",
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
            path: "/\(accountId)/search.json",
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
            path: "/\(accountId)/cards/\(cardNumber)/self_assignment.json",
            retryConfig: Metadata.retryConfig(for: "SelfAssignCard"),
            requestOptions: requestOptions
        )
    }

    public func tag(accountId: String, cardNumber: Int, req: TagCardRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "TagCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/taggings.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "TagCard"),
            requestOptions: requestOptions
        )
    }

    public func triage(accountId: String, cardNumber: Int, req: TriageCardRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "TriageCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/triage.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "TriageCard"),
            requestOptions: requestOptions
        )
    }

    public func untriage(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "UnTriageCard", resourceType: "resource", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/cards/\(cardNumber)/triage.json",
            retryConfig: Metadata.retryConfig(for: "UnTriageCard"),
            requestOptions: requestOptions
        )
    }

    public func ungold(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "UngoldCard", resourceType: "resource", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/cards/\(cardNumber)/goldness.json",
            retryConfig: Metadata.retryConfig(for: "UngoldCard"),
            requestOptions: requestOptions
        )
    }

    public func unpin(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "UnpinCard", resourceType: "card", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/cards/\(cardNumber)/pin.json",
            retryConfig: Metadata.retryConfig(for: "UnpinCard"),
            requestOptions: requestOptions
        )
    }

    public func unwatch(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "UnwatchCard", resourceType: "card", isMutation: true),
            method: "DELETE",
            path: "/\(accountId)/cards/\(cardNumber)/watch.json",
            retryConfig: Metadata.retryConfig(for: "UnwatchCard"),
            requestOptions: requestOptions
        )
    }

    public func update(accountId: String, cardNumber: Int, req: UpdateCardRequest, requestOptions: RequestOptions = .init()) async throws -> Card {
        return try await request(
            OperationInfo(service: "Cards", operation: "UpdateCard", resourceType: "card", isMutation: true),
            method: "PATCH",
            path: "/\(accountId)/cards/\(cardNumber)",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateCard"),
            requestOptions: requestOptions
        )
    }

    public func watch(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Cards", operation: "WatchCard", resourceType: "card", isMutation: true),
            method: "POST",
            path: "/\(accountId)/cards/\(cardNumber)/watch.json",
            retryConfig: Metadata.retryConfig(for: "WatchCard"),
            requestOptions: requestOptions
        )
    }
}
