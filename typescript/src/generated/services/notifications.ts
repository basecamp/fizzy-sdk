/**
 * Notifications service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { Page, PageReadOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export type Notification = components["schemas"]["Notification"];

export interface BulkReadNotificationsRequest {
  /** Ignored: Notifications::BulkReadingsController reads no ids and marks every unread notification read whatever this holds. */
  notificationIds?: string[];
}

export interface TrayNotificationtrayOptions extends PaginationOptions {
  includeRead?: boolean;
}

export class NotificationsService extends BaseService {

  /**
   * Lists the caller's notifications. It takes no read/unread filter: the first page holds up to 100 unread notifications followed by a page of read ones, and later pages hold read ones only.
   */
  async list(options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<Notification>> {
    return this.requestPaginated(
      {
        service: "Notifications",
        operation: "ListNotifications",
        resourceType: "notifications",
        isMutation: false,
      },
      (init) => this.client.GET("/notifications.json" as never, {
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * Lists the caller's notifications. It takes no read/unread filter: the first page holds up to 100 unread notifications followed by a page of read ones, and later pages hold read ones only. — one page.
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
  async listPage(options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<Notification>> {
    return this.requestPage(
      {
        service: "Notifications",
        operation: "ListNotifications",
        resourceType: "notifications",
        isMutation: false,
      },
      (init) => this.client.GET("/notifications.json" as never, {
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * Marks every unread notification of the caller read. It takes no selection.
   */
  async bulkRead(body?: BulkReadNotificationsRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Read notifications",
        operation: "BulkReadNotifications",
        resourceType: "read_notifications",
        isMutation: true,
      },
      (init) => this.client.POST("/notifications/bulk_reading.json" as never, {
        body: { notification_ids: body?.notificationIds } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetNotificationTray
   */
  async tray(options?: TrayNotificationtrayOptions, requestOptions?: RequestOptions): Promise<ListResult<Notification>> {
    return this.request(
      {
        service: "Notification tray",
        operation: "GetNotificationTray",
        resourceType: "notification_tray",
        isMutation: false,
      },
      (init) => this.client.GET("/notifications/tray.json" as never, {
        params: { query: { "include_read": options?.includeRead } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UnreadNotification
   */
  async unread(notificationId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Notification",
        operation: "UnreadNotification",
        resourceType: "notification",
        isMutation: true,
      },
      (init) => this.client.DELETE("/notifications/{notificationId}/reading.json" as never, {
        params: { path: { notificationId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * ReadNotification
   */
  async read(notificationId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Notification",
        operation: "ReadNotification",
        resourceType: "notification",
        isMutation: true,
      },
      (init) => this.client.POST("/notifications/{notificationId}/reading.json" as never, {
        params: { path: { notificationId } },
        ...init,
      } as never),
      requestOptions,
    );
  }
}
