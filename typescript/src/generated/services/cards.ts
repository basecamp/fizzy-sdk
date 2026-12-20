/**
 * Cards service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { Page, PageReadOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export type Card = components["schemas"]["Card"];

export interface ListActivitiesActivitiesOptions extends PaginationOptions {
  creatorIds?: string[];
  boardIds?: string[];
}

/**
 * Options for listActivitiesPage: those of listActivities without `maxItems`, plus
 * the continuation from an earlier page.
 */
export interface ListActivitiesPageActivitiesOptions extends Omit<ListActivitiesActivitiesOptions, "maxItems">, PageReadOptions {}

export interface ListCardsOptions extends PaginationOptions {
  boardIds?: string[];
  tagIds?: string[];
  assigneeIds?: string[];
  creatorIds?: string[];
  closerIds?: string[];
  cardIds?: string[];
  columnIds?: string[];
  /** Which cards to list. Only published cards are ever listed. By default closed cards and cards postponed to Not Now are left out: "closed", closure or closer_ids brings closed cards in, "not_now" lists postponed ones, and naming cards in card_ids lifts both exclusions for those cards. Each index then selects among what remains. "all" (default): no further selection. "maybe": open, not-postponed cards awaiting triage (in no column). "stalled" and "postponing_soon": open, not-postponed cards of that kind, even where closure, closer_ids or card_ids would bring others in. "golden": golden cards. "closed": closed cards. "not_now": open cards postponed to Not Now, always most recently active first (sorted_by has no effect). "draft" lists nothing, since drafts are never listed. Any other value lists the same cards as "all". */
  indexedBy?: string;
  /** "latest" (default, most recently active first), "newest" or "oldest" (by creation). Any other value sorts as "latest". */
  sortedBy?: string;
  /** "unassigned" lists only cards with no assignee; any other value is ignored. */
  assignmentStatus?: string;
  /** Created within: "today", "yesterday", "thisweek", "lastweek", "thismonth", "lastmonth", "thisyear" or "lastyear"; any other value is ignored. */
  creation?: string;
  /** Closed within: "today", "yesterday", "thisweek", "lastweek", "thismonth", "lastmonth", "thisyear" or "lastyear"; any other value is ignored. */
  closure?: string;
  terms?: string[];
}

/**
 * Options for listPage: those of list without `maxItems`, plus
 * the continuation from an earlier page.
 */
export interface ListPageCardsOptions extends Omit<ListCardsOptions, "maxItems">, PageReadOptions {}

export interface CreateCardRequest {
  /** Title */
  title: string;
  /** The board to create the card on. Required: without it the request is a 404. */
  boardId: string;
  /** Rich text description (HTML) */
  description?: string;
  /** The signed blob id of an image uploaded with CreateDirectUpload. A caller that can't make the upload has no value to send here. */
  image?: string;
  /**  (format: RFC3339) */
  createdAt?: string;
  /**  (format: RFC3339) */
  lastActiveAt?: string;
}

export interface UpdateCardRequest {
  /** Title */
  title?: string;
  /** Rich text (HTML). Omit it to leave the description as it is; "" clears it. */
  description?: string;
  /** The signed blob id of an image uploaded with CreateDirectUpload. A caller that can't make the upload has no value to send here. */
  image?: string;
  /**  (format: RFC3339) */
  createdAt?: string;
}

export interface AssignCardRequest {
  assigneeId: string;
}

export interface MoveCardRequest {
  /** The destination board. No column can be named: a card moved to another board arrives there in no column. A published, open card that isn't postponed then awaits triage; a draft, closed or postponed card keeps its state. Naming the board the card is already on changes nothing. */
  boardId: string;
}

export interface TagCardRequest {
  /** The tag's title; surrounding whitespace and a leading "#" are stripped. */
  tagTitle: string;
}

export interface TriageCardRequest {
  /** A column on the card's board. Required: the controller finds it unconditionally. */
  columnId: string;
}

export interface SearchCardsSearchcardsOptions extends PaginationOptions {
  q: string;
}

/**
 * Options for searchCardsPage: those of searchCards without `maxItems`, plus
 * the continuation from an earlier page.
 */
export interface SearchCardsPageSearchcardsOptions extends Omit<SearchCardsSearchcardsOptions, "maxItems" | "q">, PageReadOptions {
  /** Required without a continuation; ignored with one. */
  q?: string;
}

export class CardsService extends BaseService {

  /**
   * ListActivities
   */
  async listActivities(options?: ListActivitiesActivitiesOptions, requestOptions?: RequestOptions): Promise<ListResult<components["schemas"]["Activity"]>> {
    return this.requestPaginated(
      {
        service: "Activities",
        operation: "ListActivities",
        resourceType: "activities",
        isMutation: false,
      },
      (init) => this.client.GET("/activities.json" as never, {
        params: { query: { "creator_ids[]": options?.creatorIds, "board_ids[]": options?.boardIds } },
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListActivities — one page.
   *
   * The single-page read of {@link listActivities}: exactly one request, no Link
   * following. Pass the returned `next` back as `options.continuation` to read
   * the page after it. An absent or empty continuation reads the first page.
   * With a continuation set, the request is a GET to exactly that URL and the
   * filter options are ignored: the continuation carries the query of the read
   * it continues.
   *
   * @throws {FizzyError} `usage`, before any request is sent, for a continuation
   * that is not an absolute URL on the configured origin or whose path is not
   * the one this call's path parameters build (the account's included)
   */
  async listActivitiesPage(options?: ListActivitiesPageActivitiesOptions, requestOptions?: RequestOptions): Promise<Page<components["schemas"]["Activity"]>> {
    return this.requestPage(
      {
        service: "Activities",
        operation: "ListActivities",
        resourceType: "activities",
        isMutation: false,
      },
      (init) => this.client.GET("/activities.json" as never, {
        params: { query: { "creator_ids[]": options?.creatorIds, "board_ids[]": options?.boardIds } },
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * ListClosedCards
   */
  async listClosedCards(boardId: string, options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<Card>> {
    return this.requestPaginated(
      {
        service: "Closed cards",
        operation: "ListClosedCards",
        resourceType: "closed_cards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/columns/closed.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListClosedCards — one page.
   *
   * The single-page read of {@link listClosedCards}: exactly one request, no Link
   * following. Pass the returned `next` back as `options.continuation` to read
   * the page after it. An absent or empty continuation reads the first page.
   * With a continuation set, the request is a GET to exactly that URL.
   * The path parameters are required either way: a continuation whose path is
   * not the one they build is refused.
   *
   * @throws {FizzyError} `usage`, before any request is sent, for a continuation
   * that is not an absolute URL on the configured origin or whose path is not
   * the one this call's path parameters build (the account's included)
   */
  async listClosedCardsPage(boardId: string, options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<Card>> {
    return this.requestPage(
      {
        service: "Closed cards",
        operation: "ListClosedCards",
        resourceType: "closed_cards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/columns/closed.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * ListPostponedCards
   */
  async listPostponedCards(boardId: string, options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<Card>> {
    return this.requestPaginated(
      {
        service: "Postponed cards",
        operation: "ListPostponedCards",
        resourceType: "postponed_cards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/columns/not_now.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListPostponedCards — one page.
   *
   * The single-page read of {@link listPostponedCards}: exactly one request, no Link
   * following. Pass the returned `next` back as `options.continuation` to read
   * the page after it. An absent or empty continuation reads the first page.
   * With a continuation set, the request is a GET to exactly that URL.
   * The path parameters are required either way: a continuation whose path is
   * not the one they build is refused.
   *
   * @throws {FizzyError} `usage`, before any request is sent, for a continuation
   * that is not an absolute URL on the configured origin or whose path is not
   * the one this call's path parameters build (the account's included)
   */
  async listPostponedCardsPage(boardId: string, options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<Card>> {
    return this.requestPage(
      {
        service: "Postponed cards",
        operation: "ListPostponedCards",
        resourceType: "postponed_cards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/columns/not_now.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * ListStreamCards
   */
  async listStreamCards(boardId: string, options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<Card>> {
    return this.requestPaginated(
      {
        service: "Stream cards",
        operation: "ListStreamCards",
        resourceType: "stream_cards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/columns/stream.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListStreamCards — one page.
   *
   * The single-page read of {@link listStreamCards}: exactly one request, no Link
   * following. Pass the returned `next` back as `options.continuation` to read
   * the page after it. An absent or empty continuation reads the first page.
   * With a continuation set, the request is a GET to exactly that URL.
   * The path parameters are required either way: a continuation whose path is
   * not the one they build is refused.
   *
   * @throws {FizzyError} `usage`, before any request is sent, for a continuation
   * that is not an absolute URL on the configured origin or whose path is not
   * the one this call's path parameters build (the account's included)
   */
  async listStreamCardsPage(boardId: string, options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<Card>> {
    return this.requestPage(
      {
        service: "Stream cards",
        operation: "ListStreamCards",
        resourceType: "stream_cards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/columns/stream.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * ListColumnCards
   */
  async listColumnCards(boardId: string, columnId: string, options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<Card>> {
    return this.requestPaginated(
      {
        service: "Column cards",
        operation: "ListColumnCards",
        resourceType: "column_cards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/columns/{columnId}/cards.json" as never, {
        params: { path: { boardId, columnId } },
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListColumnCards — one page.
   *
   * The single-page read of {@link listColumnCards}: exactly one request, no Link
   * following. Pass the returned `next` back as `options.continuation` to read
   * the page after it. An absent or empty continuation reads the first page.
   * With a continuation set, the request is a GET to exactly that URL.
   * The path parameters are required either way: a continuation whose path is
   * not the one they build is refused.
   *
   * @throws {FizzyError} `usage`, before any request is sent, for a continuation
   * that is not an absolute URL on the configured origin or whose path is not
   * the one this call's path parameters build (the account's included)
   */
  async listColumnCardsPage(boardId: string, columnId: string, options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<Card>> {
    return this.requestPage(
      {
        service: "Column cards",
        operation: "ListColumnCards",
        resourceType: "column_cards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/columns/{columnId}/cards.json" as never, {
        params: { path: { boardId, columnId } },
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * ListCards
   */
  async list(options?: ListCardsOptions, requestOptions?: RequestOptions): Promise<ListResult<Card>> {
    return this.requestPaginated(
      {
        service: "Cards",
        operation: "ListCards",
        resourceType: "cards",
        isMutation: false,
      },
      (init) => this.client.GET("/cards.json" as never, {
        params: { query: { "board_ids[]": options?.boardIds, "tag_ids[]": options?.tagIds, "assignee_ids[]": options?.assigneeIds, "creator_ids[]": options?.creatorIds, "closer_ids[]": options?.closerIds, "card_ids[]": options?.cardIds, "column_ids[]": options?.columnIds, "indexed_by": options?.indexedBy, "sorted_by": options?.sortedBy, "assignment_status": options?.assignmentStatus, "creation": options?.creation, "closure": options?.closure, "terms[]": options?.terms } },
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListCards — one page.
   *
   * The single-page read of {@link list}: exactly one request, no Link
   * following. Pass the returned `next` back as `options.continuation` to read
   * the page after it. An absent or empty continuation reads the first page.
   * With a continuation set, the request is a GET to exactly that URL and the
   * filter options are ignored: the continuation carries the query of the read
   * it continues.
   *
   * @throws {FizzyError} `usage`, before any request is sent, for a continuation
   * that is not an absolute URL on the configured origin or whose path is not
   * the one this call's path parameters build (the account's included)
   */
  async listPage(options?: ListPageCardsOptions, requestOptions?: RequestOptions): Promise<Page<Card>> {
    return this.requestPage(
      {
        service: "Cards",
        operation: "ListCards",
        resourceType: "cards",
        isMutation: false,
      },
      (init) => this.client.GET("/cards.json" as never, {
        params: { query: { "board_ids[]": options?.boardIds, "tag_ids[]": options?.tagIds, "assignee_ids[]": options?.assigneeIds, "creator_ids[]": options?.creatorIds, "closer_ids[]": options?.closerIds, "card_ids[]": options?.cardIds, "column_ids[]": options?.columnIds, "indexed_by": options?.indexedBy, "sorted_by": options?.sortedBy, "assignment_status": options?.assignmentStatus, "creation": options?.creation, "closure": options?.closure, "terms[]": options?.terms } },
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * CreateCard
   */
  async create(body: CreateCardRequest, requestOptions?: RequestOptions): Promise<Card> {
    return this.request(
      {
        service: "Card",
        operation: "CreateCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards.json" as never, {
        body: { title: body.title, board_id: body.boardId, description: body.description, image: body.image, created_at: body.createdAt, last_active_at: body.lastActiveAt } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeleteCard
   */
  async delete(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "DeleteCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetCard
   */
  async get(cardNumber: number, requestOptions?: RequestOptions): Promise<Card> {
    return this.request(
      {
        service: "Card",
        operation: "GetCard",
        resourceType: "card",
        isMutation: false,
      },
      (init) => this.client.GET("/cards/{cardNumber}" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Updates a card. Send at least one of title, description, image or created_at: an empty body is a 400. Moving a card between columns is TriageCard, and between boards MoveCard.
   */
  async update(cardNumber: number, body?: UpdateCardRequest, requestOptions?: RequestOptions): Promise<Card> {
    return this.request(
      {
        service: "Card",
        operation: "UpdateCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.PATCH("/cards/{cardNumber}" as never, {
        params: { path: { cardNumber } },
        body: { title: body?.title, description: body?.description, image: body?.image, created_at: body?.createdAt } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Assigns the user to the card, or unassigns them if they are already assigned. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
   */
  async assign(cardNumber: number, body: AssignCardRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "AssignCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/assignments.json" as never, {
        params: { path: { cardNumber } },
        body: { assignee_id: body.assigneeId } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * MoveCard
   */
  async move(cardNumber: number, body: MoveCardRequest, requestOptions?: RequestOptions): Promise<Card> {
    return this.request(
      {
        service: "Card",
        operation: "MoveCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.PATCH("/cards/{cardNumber}/board.json" as never, {
        params: { path: { cardNumber } },
        body: { board_id: body.boardId } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * ReopenCard
   */
  async reopen(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "ReopenCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/closure.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * CloseCard
   */
  async close(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "CloseCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/closure.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UngoldCard
   */
  async ungold(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "UngoldCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/goldness.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GoldCard
   */
  async gold(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "GoldCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/goldness.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeleteCardImage
   */
  async deleteImage(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card image",
        operation: "DeleteCardImage",
        resourceType: "card_image",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/image.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Moves the card to Not Now. Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
   */
  async postpone(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "PostponeCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/not_now.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Unpins the card for the caller. Unpinning a card the caller hasn't pinned currently fails with a 500, so a retry after a success fails: not idempotent.
   */
  async unpin(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "UnpinCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/pin.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * PinCard
   */
  async pin(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "PinCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/pin.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * PublishCard
   */
  async publishCard(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Publishcard",
        operation: "PublishCard",
        resourceType: "publishcard",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/publish.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Assigns the caller to the card, or unassigns them if they are already assigned. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
   */
  async selfAssign(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "SelfAssignCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/self_assignment.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Tags the card, or untags it if it already has the tag. The tag is created when the account has none with that title. This is a toggle: calling it again undoes it, and both outcomes return 204, so a retry or a repeat reverses the first call. Check the card first when the outcome matters.
   */
  async tag(cardNumber: number, body: TagCardRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "TagCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/taggings.json" as never, {
        params: { path: { cardNumber } },
        body: { tag_title: body.tagTitle } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Sends the card back to triage (Maybe?). Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
   */
  async untriage(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "UnTriageCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/triage.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Triages the card into a column of its board. Each call records an event, which notifies webhooks and adds a system comment to the card, even when the card's state doesn't change, so it is not safe to retry.
   */
  async triage(cardNumber: number, body: TriageCardRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "TriageCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/triage.json" as never, {
        params: { path: { cardNumber } },
        body: { column_id: body.columnId } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UnwatchCard
   */
  async unwatch(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "UnwatchCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/watch.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * WatchCard
   */
  async watch(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card",
        operation: "WatchCard",
        resourceType: "card",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/watch.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * SearchCards
   */
  async searchCards(options?: SearchCardsSearchcardsOptions, requestOptions?: RequestOptions): Promise<ListResult<Card>> {
    return this.requestPaginated(
      {
        service: "Searchcards",
        operation: "SearchCards",
        resourceType: "searchcards",
        isMutation: false,
      },
      (init) => this.client.GET("/search.json" as never, {
        params: { query: { "q": options?.q } },
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * SearchCards — one page.
   *
   * The single-page read of {@link searchCards}: exactly one request, no Link
   * following. Pass the returned `next` back as `options.continuation` to read
   * the page after it. An absent or empty continuation reads the first page.
   * With a continuation set, the request is a GET to exactly that URL and the
   * filter options are ignored: the continuation carries the query of the read
   * it continues.
   * `q` is needed only without a continuation.
   *
   * @throws {FizzyError} `usage`, before any request is sent, for a continuation
   * that is not an absolute URL on the configured origin or whose path is not
   * the one this call's path parameters build (the account's included),
   * or for a first page missing a required query parameter
   */
  async searchCardsPage(options?: SearchCardsPageSearchcardsOptions, requestOptions?: RequestOptions): Promise<Page<Card>> {
    return this.requestPage(
      {
        service: "Searchcards",
        operation: "SearchCards",
        resourceType: "searchcards",
        isMutation: false,
      },
      (init) => this.client.GET("/search.json" as never, {
        params: { query: { "q": options?.q } },
        ...init,
      } as never),
      options?.continuation,
      { "q": options?.q },
      requestOptions,
    );
  }
}
