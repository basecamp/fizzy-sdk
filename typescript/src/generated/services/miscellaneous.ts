/**
 * Miscellaneous service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export interface CreateAccessTokenRequest {
  /** Rich text description (HTML) */
  description: string;
  permission: string;
}

export interface UpdateAccountEntropyRequest {
  /** Days of inactivity before a card is auto-postponed. One of 3, 7, 11, 30, 90 or 365 (Entropy::AUTO_POSTPONE_PERIODS_IN_DAYS); any other value is rejected with 422. Required: an empty body is a 400. */
  autoPostponePeriodInDays: number;
}

export interface UpdateJoinCodeRequest {
  /** How many times the join code can be redeemed. Fizzy accepts up to 10,000,000,000, but this 32-bit field holds at most 2,147,483,647. Required: an empty body is a 400. */
  usageLimit: number;
}

export interface UpdateAccountSettingsRequest {
  /** The account name. Required: the controller expects an `account` object, so an empty body is a 400. */
  name: string;
}

export interface UpdateBoardEntropyRequest {
  /** Days of inactivity before a card is auto-postponed. One of 3, 7, 11, 30, 90 or 365 (Entropy::AUTO_POSTPONE_PERIODS_IN_DAYS); any other value is rejected with 422. Required: an empty body is a 400. */
  autoPostponePeriodInDays: number;
}

export interface UpdateBoardInvolvementRequest {
  /** The caller's involvement with the board: "access_only" or "watching" (Access#involvement). Required: the controller assigns it unconditionally. */
  involvement: string;
}

export interface UpdateNotificationSettingsRequest {
  /** "never", "every_few_hours", "daily" or "weekly" (User::Settings#bundle_email_frequency). Required: an empty body is a 400. */
  bundleEmailFrequency: string;
}

export interface CreatePushSubscriptionRequest {
  endpoint: string;
  p256dhKey: string;
  authKey: string;
}

export interface UpdateUserRoleRequest {
  /** "member" or "admin". Any other value, including "owner", sets the role to "member" (Users::RolesController#role_params), so a typo demotes. */
  role: string;
}

export class MiscellaneousService extends BaseService {

  /**
   * ListAccessTokens
   */
  async listAccessTokens(requestOptions?: RequestOptions): Promise<ListResult<components["schemas"]["AccessToken"]>> {
    return this.request(
      {
        service: "Access tokens",
        operation: "ListAccessTokens",
        resourceType: "access_tokens",
        isMutation: false,
      },
      (init) => this.client.GET("/my/access_tokens.json" as never, {
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * CreateAccessToken
   */
  async createAccessToken(body: CreateAccessTokenRequest, requestOptions?: RequestOptions): Promise<components["schemas"]["AccessToken"]> {
    return this.request(
      {
        service: "Access token",
        operation: "CreateAccessToken",
        resourceType: "access_token",
        isMutation: true,
      },
      (init) => this.client.POST("/my/access_tokens.json" as never, {
        body: { description: body.description, permission: body.permission } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeleteAccessToken
   */
  async deleteAccessToken(accessTokenId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Access token",
        operation: "DeleteAccessToken",
        resourceType: "access_token",
        isMutation: true,
      },
      (init) => this.client.DELETE("/my/access_tokens/{accessTokenId}" as never, {
        params: { path: { accessTokenId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UpdateAccountEntropy
   */
  async updateAccountEntropy(body: UpdateAccountEntropyRequest, requestOptions?: RequestOptions): Promise<components["schemas"]["AccountSettings"]> {
    return this.request(
      {
        service: "Account entropy",
        operation: "UpdateAccountEntropy",
        resourceType: "account_entropy",
        isMutation: true,
      },
      (init) => this.client.PUT("/account/entropy.json" as never, {
        body: { auto_postpone_period_in_days: body.autoPostponePeriodInDays } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * CreateAccountExport
   */
  async createAccountExport(requestOptions?: RequestOptions): Promise<components["schemas"]["AccountExport"]> {
    return this.request(
      {
        service: "Account export",
        operation: "CreateAccountExport",
        resourceType: "account_export",
        isMutation: true,
      },
      (init) => this.client.POST("/account/exports.json" as never, {
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetAccountExport
   */
  async accountExport(exportId: string, requestOptions?: RequestOptions): Promise<components["schemas"]["AccountExport"]> {
    return this.request(
      {
        service: "Account export",
        operation: "GetAccountExport",
        resourceType: "account_export",
        isMutation: false,
      },
      (init) => this.client.GET("/account/exports/{exportId}" as never, {
        params: { path: { exportId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Replaces the join code with a newly generated one and resets its usage count. Each call mints a different code and invalidates the previous one, so a retry invalidates the code the first call issued: not idempotent.
   */
  async resetJoinCode(requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Resetjoincode",
        operation: "ResetJoinCode",
        resourceType: "resetjoincode",
        isMutation: true,
      },
      (init) => this.client.DELETE("/account/join_code.json" as never, {
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetJoinCode
   */
  async joinCode(requestOptions?: RequestOptions): Promise<components["schemas"]["JoinCode"]> {
    return this.request(
      {
        service: "Join code",
        operation: "GetJoinCode",
        resourceType: "join_code",
        isMutation: false,
      },
      (init) => this.client.GET("/account/join_code.json" as never, {
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UpdateJoinCode
   */
  async updateJoinCode(body: UpdateJoinCodeRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Join code",
        operation: "UpdateJoinCode",
        resourceType: "join_code",
        isMutation: true,
      },
      (init) => this.client.PATCH("/account/join_code.json" as never, {
        body: { usage_limit: body.usageLimit } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetAccountSettings
   */
  async accountSettings(requestOptions?: RequestOptions): Promise<components["schemas"]["AccountSettings"]> {
    return this.request(
      {
        service: "Account settings",
        operation: "GetAccountSettings",
        resourceType: "account_settings",
        isMutation: false,
      },
      (init) => this.client.GET("/account/settings.json" as never, {
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UpdateAccountSettings
   */
  async updateAccountSettings(body: UpdateAccountSettingsRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Account settings",
        operation: "UpdateAccountSettings",
        resourceType: "account_settings",
        isMutation: true,
      },
      (init) => this.client.PATCH("/account/settings.json" as never, {
        body: { name: body.name } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UpdateBoardEntropy
   */
  async updateBoardEntropy(boardId: string, body: UpdateBoardEntropyRequest, requestOptions?: RequestOptions): Promise<components["schemas"]["Board"]> {
    return this.request(
      {
        service: "Board entropy",
        operation: "UpdateBoardEntropy",
        resourceType: "board_entropy",
        isMutation: true,
      },
      (init) => this.client.PUT("/boards/{boardId}/entropy.json" as never, {
        params: { path: { boardId } },
        body: { auto_postpone_period_in_days: body.autoPostponePeriodInDays } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UpdateBoardInvolvement
   */
  async updateBoardInvolvement(boardId: string, body: UpdateBoardInvolvementRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Board involvement",
        operation: "UpdateBoardInvolvement",
        resourceType: "board_involvement",
        isMutation: true,
      },
      (init) => this.client.PATCH("/boards/{boardId}/involvement.json" as never, {
        params: { path: { boardId } },
        body: { involvement: body.involvement } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Marks the caller's notification for the card unread. When the caller has no notification for the card, the call succeeds without changing anything.
   */
  async markCardUnread(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Markcardunread",
        operation: "MarkCardUnread",
        resourceType: "markcardunread",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/reading.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Marks the caller's notification for the card read. When the caller has no notification for the card, the call succeeds without changing anything.
   */
  async markCardRead(cardNumber: number, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Markcardread",
        operation: "MarkCardRead",
        resourceType: "markcardread",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/reading.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Swaps the column with its left neighbor. Each call moves it again, so it is not idempotent; at the leftmost edge there is no neighbor and the call succeeds without changing anything.
   */
  async moveColumnLeft(columnId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Column left",
        operation: "MoveColumnLeft",
        resourceType: "column_left",
        isMutation: true,
      },
      (init) => this.client.POST("/columns/{columnId}/left_position.json" as never, {
        params: { path: { columnId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Swaps the column with its right neighbor. Each call moves it again, so it is not idempotent; at the rightmost edge there is no neighbor and the call succeeds without changing anything.
   */
  async moveColumnRight(columnId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Column right",
        operation: "MoveColumnRight",
        resourceType: "column_right",
        isMutation: true,
      },
      (init) => this.client.POST("/columns/{columnId}/right_position.json" as never, {
        params: { path: { columnId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetNotificationSettings
   */
  async notificationSettings(requestOptions?: RequestOptions): Promise<components["schemas"]["NotificationSettings"]> {
    return this.request(
      {
        service: "Notification settings",
        operation: "GetNotificationSettings",
        resourceType: "notification_settings",
        isMutation: false,
      },
      (init) => this.client.GET("/notifications/settings.json" as never, {
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UpdateNotificationSettings
   */
  async updateNotificationSettings(body: UpdateNotificationSettingsRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Notification settings",
        operation: "UpdateNotificationSettings",
        resourceType: "notification_settings",
        isMutation: true,
      },
      (init) => this.client.PATCH("/notifications/settings.json" as never, {
        body: { bundle_email_frequency: body.bundleEmailFrequency } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeleteUserAvatar
   */
  async deleteUserAvatar(userId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "User avatar",
        operation: "DeleteUserAvatar",
        resourceType: "user_avatar",
        isMutation: true,
      },
      (init) => this.client.DELETE("/users/{userId}/avatar" as never, {
        params: { path: { userId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * CreatePushSubscription
   */
  async createPushSubscription(userId: string, body: CreatePushSubscriptionRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Push subscription",
        operation: "CreatePushSubscription",
        resourceType: "push_subscription",
        isMutation: true,
      },
      (init) => this.client.POST("/users/{userId}/push_subscriptions.json" as never, {
        params: { path: { userId } },
        body: { endpoint: body.endpoint, p256dh_key: body.p256dhKey, auth_key: body.authKey } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeletePushSubscription
   */
  async deletePushSubscription(userId: string, pushSubscriptionId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Push subscription",
        operation: "DeletePushSubscription",
        resourceType: "push_subscription",
        isMutation: true,
      },
      (init) => this.client.DELETE("/users/{userId}/push_subscriptions/{pushSubscriptionId}" as never, {
        params: { path: { userId, pushSubscriptionId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UpdateUserRole
   */
  async updateUserRole(userId: string, body: UpdateUserRoleRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "User role",
        operation: "UpdateUserRole",
        resourceType: "user_role",
        isMutation: true,
      },
      (init) => this.client.PATCH("/users/{userId}/role.json" as never, {
        params: { path: { userId } },
        body: { role: body.role } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }
}
