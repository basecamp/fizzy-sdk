/**
 * Boards service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { Page, PageReadOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export type Board = components["schemas"]["Board"];

export interface CreateBoardRequest {
  /** Display name */
  name: string;
  allAccess?: boolean;
  /** Days of inactivity before a card is auto-postponed. One of 3, 7, 11, 30, 90 or 365; any other value is rejected with 422. */
  autoPostponePeriodInDays?: number;
  publicDescription?: string;
}

export interface UpdateBoardRequest {
  /** Display name */
  name?: string;
  allAccess?: boolean;
  /** Days of inactivity before a card is auto-postponed. One of 3, 7, 11, 30, 90 or 365; any other value is rejected with 422. */
  autoPostponePeriodInDays?: number;
  /** Rich text (HTML). Omit it to leave the description as it is; "" clears it. */
  publicDescription?: string;
  /** Replaces the membership of a board whose all_access is false (after this update's all_access, if sent, applies): the users listed are granted access and every current member not listed loses it, the caller included, in which case the reply is a 204 with no board. On a board whose access is open to everyone (all_access true), it revokes nobody: every active user keeps access and the list changes nothing. Ids that aren't active users of the account are ignored. Omit it to leave access unchanged. It can't be sent alone (see the operation). */
  userIds?: string[];
}

export interface ListBoardAccessesBoardaccessesOptions extends PaginationOptions {
  page?: number;
}

export class BoardsService extends BaseService {

  /**
   * ListBoards
   */
  async list(options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<Board>> {
    return this.requestPaginated(
      {
        service: "Boards",
        operation: "ListBoards",
        resourceType: "boards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards.json" as never, {
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListBoards — one page.
   *
   * The single-page read of {@link list}: exactly one request, no Link
   * following. Pass the returned `next` back as `options.continuation` to read
   * the page after it. An absent or empty continuation reads the first page.
   * With a continuation set, the request is a GET to exactly that URL.
   *
   * @throws {FizzyError} `usage`, before any request is sent, for a continuation
   * that is not an absolute URL on the configured origin or whose path is not
   * the one this call's path parameters build (the account's included)
   */
  async listPage(options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<Board>> {
    return this.requestPage(
      {
        service: "Boards",
        operation: "ListBoards",
        resourceType: "boards",
        isMutation: false,
      },
      (init) => this.client.GET("/boards.json" as never, {
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * CreateBoard
   */
  async create(body: CreateBoardRequest, requestOptions?: RequestOptions): Promise<Board> {
    return this.request(
      {
        service: "Board",
        operation: "CreateBoard",
        resourceType: "board",
        isMutation: true,
      },
      (init) => this.client.POST("/boards.json" as never, {
        body: { name: body.name, all_access: body.allAccess, auto_postpone_period_in_days: body.autoPostponePeriodInDays, public_description: body.publicDescription } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeleteBoard
   */
  async delete(boardId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Board",
        operation: "DeleteBoard",
        resourceType: "board",
        isMutation: true,
      },
      (init) => this.client.DELETE("/boards/{boardId}" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetBoard
   */
  async get(boardId: string, requestOptions?: RequestOptions): Promise<Board> {
    return this.request(
      {
        service: "Board",
        operation: "GetBoard",
        resourceType: "board",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Updates a board. Send at least one of name, all_access, auto_postpone_period_in_days or public_description: a body without any of them (including one carrying only user_ids) is a 400.
   *
   * Returns no board (undefined) when the update removes the caller's own access to the board.
   */
  async update(boardId: string, body?: UpdateBoardRequest, requestOptions?: RequestOptions): Promise<Board | undefined> {
    return this.requestOrNoContent(
      {
        service: "Board",
        operation: "UpdateBoard",
        resourceType: "board",
        isMutation: true,
      },
      (init) => this.client.PATCH("/boards/{boardId}" as never, {
        params: { path: { boardId } },
        body: { name: body?.name, all_access: body?.allAccess, auto_postpone_period_in_days: body?.autoPostponePeriodInDays, public_description: body?.publicDescription, user_ids: body?.userIds } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * ListBoardAccesses
   */
  async listBoardAccesses(boardId: string, options?: ListBoardAccessesBoardaccessesOptions, requestOptions?: RequestOptions): Promise<components["schemas"]["BoardAccesses"]> {
    return this.request(
      {
        service: "Board accesses",
        operation: "ListBoardAccesses",
        resourceType: "board_accesses",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/accesses.json" as never, {
        params: { path: { boardId }, query: { "page": options?.page } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UnpublishBoard
   */
  async unpublishBoard(boardId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Unpublishboard",
        operation: "UnpublishBoard",
        resourceType: "unpublishboard",
        isMutation: true,
      },
      (init) => this.client.DELETE("/boards/{boardId}/publication.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * PublishBoard
   */
  async publishBoard(boardId: string, requestOptions?: RequestOptions): Promise<Board> {
    return this.request(
      {
        service: "Publishboard",
        operation: "PublishBoard",
        resourceType: "publishboard",
        isMutation: true,
      },
      (init) => this.client.POST("/boards/{boardId}/publication.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      requestOptions,
    );
  }
}
