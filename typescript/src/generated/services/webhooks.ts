/**
 * Webhooks service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { Page, PageReadOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export type Webhook = components["schemas"]["Webhook"];

export interface CreateWebhookRequest {
  /** Display name */
  name: string;
  url: string;
  /** The events to deliver, from: "card_assigned", "card_closed", "card_postponed", "card_auto_postponed", "card_board_changed", "card_published", "card_reopened", "card_sent_back_to_triage", "card_triaged", "card_unassigned" and "comment_created". Unknown actions are dropped silently. A webhook created without any receives no deliveries. */
  subscribedActions?: string[];
}

export interface UpdateWebhookRequest {
  /** Display name */
  name?: string;
  /** The events to deliver, from: "card_assigned", "card_closed", "card_postponed", "card_auto_postponed", "card_board_changed", "card_published", "card_reopened", "card_sent_back_to_triage", "card_triaged", "card_unassigned" and "comment_created". Unknown actions are dropped silently. The list replaces the current subscription. */
  subscribedActions?: string[];
}

export class WebhooksService extends BaseService {

  /**
   * Lists the board's webhooks. Fizzy pages this list (a Link header with rel="next"); this operation returns the first page.
   */
  async list(boardId: string, options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<Webhook>> {
    return this.requestPaginated(
      {
        service: "Webhooks",
        operation: "ListWebhooks",
        resourceType: "webhooks",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/webhooks.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * Lists the board's webhooks. Fizzy pages this list (a Link header with rel="next"); this operation returns the first page. — one page.
   *
   * The single-page read of {@link list}: exactly one request, no Link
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
  async listPage(boardId: string, options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<Webhook>> {
    return this.requestPage(
      {
        service: "Webhooks",
        operation: "ListWebhooks",
        resourceType: "webhooks",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/webhooks.json" as never, {
        params: { path: { boardId } },
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * CreateWebhook
   */
  async create(boardId: string, body: CreateWebhookRequest, requestOptions?: RequestOptions): Promise<Webhook> {
    return this.request(
      {
        service: "Webhook",
        operation: "CreateWebhook",
        resourceType: "webhook",
        isMutation: true,
      },
      (init) => this.client.POST("/boards/{boardId}/webhooks.json" as never, {
        params: { path: { boardId } },
        body: { name: body.name, url: body.url, subscribed_actions: body.subscribedActions } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeleteWebhook
   */
  async delete(boardId: string, webhookId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Webhook",
        operation: "DeleteWebhook",
        resourceType: "webhook",
        isMutation: true,
      },
      (init) => this.client.DELETE("/boards/{boardId}/webhooks/{webhookId}" as never, {
        params: { path: { boardId, webhookId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetWebhook
   */
  async get(boardId: string, webhookId: string, requestOptions?: RequestOptions): Promise<Webhook> {
    return this.request(
      {
        service: "Webhook",
        operation: "GetWebhook",
        resourceType: "webhook",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/webhooks/{webhookId}" as never, {
        params: { path: { boardId, webhookId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Updates a webhook's name or subscribed actions. Send at least one: an empty body is a 400. The URL can't change after creation; delete the webhook and create a new one.
   */
  async update(boardId: string, webhookId: string, body?: UpdateWebhookRequest, requestOptions?: RequestOptions): Promise<Webhook> {
    return this.request(
      {
        service: "Webhook",
        operation: "UpdateWebhook",
        resourceType: "webhook",
        isMutation: true,
      },
      (init) => this.client.PATCH("/boards/{boardId}/webhooks/{webhookId}" as never, {
        params: { path: { boardId, webhookId } },
        body: { name: body?.name, subscribed_actions: body?.subscribedActions } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * ActivateWebhook
   */
  async activate(boardId: string, webhookId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Webhook",
        operation: "ActivateWebhook",
        resourceType: "webhook",
        isMutation: true,
      },
      (init) => this.client.POST("/boards/{boardId}/webhooks/{webhookId}/activation.json" as never, {
        params: { path: { boardId, webhookId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * ListWebhookDeliveries
   */
  async listWebhookDeliveries(boardId: string, webhookId: string, options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<components["schemas"]["WebhookDelivery"]>> {
    return this.requestPaginated(
      {
        service: "Webhook deliveries",
        operation: "ListWebhookDeliveries",
        resourceType: "webhook_deliveries",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/webhooks/{webhookId}/deliveries.json" as never, {
        params: { path: { boardId, webhookId } },
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListWebhookDeliveries — one page.
   *
   * The single-page read of {@link listWebhookDeliveries}: exactly one request, no Link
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
  async listWebhookDeliveriesPage(boardId: string, webhookId: string, options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<components["schemas"]["WebhookDelivery"]>> {
    return this.requestPage(
      {
        service: "Webhook deliveries",
        operation: "ListWebhookDeliveries",
        resourceType: "webhook_deliveries",
        isMutation: false,
      },
      (init) => this.client.GET("/boards/{boardId}/webhooks/{webhookId}/deliveries.json" as never, {
        params: { path: { boardId, webhookId } },
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }
}
