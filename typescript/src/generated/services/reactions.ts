/**
 * Reactions service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export type Reaction = components["schemas"]["Reaction"];

export interface CreateCommentReactionRequest {
  /** Text content */
  content: string;
}

export interface CreateCardReactionRequest {
  /** Text content */
  content: string;
}

export class ReactionsService extends BaseService {

  /**
   * ListCommentReactions
   */
  async listForComment(cardNumber: number, commentId: string, requestOptions?: RequestOptions): Promise<ListResult<Reaction>> {
    return this.request(
      {
        service: "Comment reactions",
        operation: "ListCommentReactions",
        resourceType: "comment_reactions",
        isMutation: false,
      },
      (init) => this.client.GET("/cards/{cardNumber}/comments/{commentId}/reactions.json" as never, {
        params: { path: { cardNumber, commentId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * CreateCommentReaction
   */
  async createForComment(cardNumber: number, commentId: string, body: CreateCommentReactionRequest, requestOptions?: RequestOptions): Promise<Reaction> {
    return this.request(
      {
        service: "Comment reaction",
        operation: "CreateCommentReaction",
        resourceType: "comment_reaction",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/comments/{commentId}/reactions.json" as never, {
        params: { path: { cardNumber, commentId } },
        body: { content: body.content } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeleteCommentReaction
   */
  async deleteForComment(cardNumber: number, commentId: string, reactionId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Comment reaction",
        operation: "DeleteCommentReaction",
        resourceType: "comment_reaction",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/comments/{commentId}/reactions/{reactionId}" as never, {
        params: { path: { cardNumber, commentId, reactionId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * ListCardReactions
   */
  async listForCard(cardNumber: number, requestOptions?: RequestOptions): Promise<ListResult<Reaction>> {
    return this.request(
      {
        service: "Card reactions",
        operation: "ListCardReactions",
        resourceType: "card_reactions",
        isMutation: false,
      },
      (init) => this.client.GET("/cards/{cardNumber}/reactions.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * CreateCardReaction
   */
  async createForCard(cardNumber: number, body: CreateCardReactionRequest, requestOptions?: RequestOptions): Promise<Reaction> {
    return this.request(
      {
        service: "Card reaction",
        operation: "CreateCardReaction",
        resourceType: "card_reaction",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/reactions.json" as never, {
        params: { path: { cardNumber } },
        body: { content: body.content } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeleteCardReaction
   */
  async deleteForCard(cardNumber: number, reactionId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Card reaction",
        operation: "DeleteCardReaction",
        resourceType: "card_reaction",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/reactions/{reactionId}" as never, {
        params: { path: { cardNumber, reactionId } },
        ...init,
      } as never),
      requestOptions,
    );
  }
}
