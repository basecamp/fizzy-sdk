/**
 * Users service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { Page, PageReadOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export type User = components["schemas"]["User"];

export interface UpdateUserRequest {
  /** The user's display name. Send it, `avatar`, or both: Fizzy answers 400 to a body with neither, and 422 to a blank name. */
  name?: string;
  /** The signed blob id of an image uploaded with CreateDirectUpload (`uploads.upload`'s `signedId`), to set as the user's avatar. A JPEG, PNG, GIF or WebP no larger than 4096 by 4096 pixels; anything else is a 422. To remove the avatar, use DeleteUserAvatar. (The endpoint also takes the file itself as a multipart upload, which this operation doesn't model: an upload sends it as JSON.) */
  avatar?: string;
}

export interface RequestEmailAddressChangeRequest {
  emailAddress: string;
}

export class UsersService extends BaseService {

  /**
   * ListUsers
   */
  async list(options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<User>> {
    return this.requestPaginated(
      {
        service: "Users",
        operation: "ListUsers",
        resourceType: "users",
        isMutation: false,
      },
      (init) => this.client.GET("/users.json" as never, {
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListUsers — one page.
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
  async listPage(options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<User>> {
    return this.requestPage(
      {
        service: "Users",
        operation: "ListUsers",
        resourceType: "users",
        isMutation: false,
      },
      (init) => this.client.GET("/users.json" as never, {
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }

  /**
   * DeactivateUser
   */
  async deactivate(userId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "User",
        operation: "DeactivateUser",
        resourceType: "user",
        isMutation: true,
      },
      (init) => this.client.DELETE("/users/{userId}" as never, {
        params: { path: { userId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetUser
   */
  async get(userId: string, requestOptions?: RequestOptions): Promise<User> {
    return this.request(
      {
        service: "User",
        operation: "GetUser",
        resourceType: "user",
        isMutation: false,
      },
      (init) => this.client.GET("/users/{userId}" as never, {
        params: { path: { userId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * UpdateUser
   */
  async update(userId: string, body?: UpdateUserRequest, requestOptions?: RequestOptions): Promise<User> {
    return this.request(
      {
        service: "User",
        operation: "UpdateUser",
        resourceType: "user",
        isMutation: true,
      },
      (init) => this.client.PATCH("/users/{userId}" as never, {
        params: { path: { userId } },
        body: { name: body?.name, avatar: body?.avatar } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * CreateUserDataExport
   */
  async createUserDataExport(userId: string, requestOptions?: RequestOptions): Promise<components["schemas"]["DataExport"]> {
    return this.request(
      {
        service: "User data export",
        operation: "CreateUserDataExport",
        resourceType: "user_data_export",
        isMutation: true,
      },
      (init) => this.client.POST("/users/{userId}/data_exports.json" as never, {
        params: { path: { userId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetUserDataExport
   */
  async userDataExport(userId: string, exportId: string, requestOptions?: RequestOptions): Promise<components["schemas"]["DataExport"]> {
    return this.request(
      {
        service: "User data export",
        operation: "GetUserDataExport",
        resourceType: "user_data_export",
        isMutation: false,
      },
      (init) => this.client.GET("/users/{userId}/data_exports/{exportId}" as never, {
        params: { path: { userId, exportId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * RequestEmailAddressChange
   */
  async requestEmailAddressChange(userId: string, body: RequestEmailAddressChangeRequest, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Requestemailaddresschange",
        operation: "RequestEmailAddressChange",
        resourceType: "requestemailaddresschange",
        isMutation: true,
      },
      (init) => this.client.POST("/users/{userId}/email_addresses.json" as never, {
        params: { path: { userId } },
        body: { email_address: body.emailAddress } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * ConfirmEmailAddressChange
   */
  async confirmEmailAddressChange(userId: string, emailAddressToken: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Confirmemailaddresschange",
        operation: "ConfirmEmailAddressChange",
        resourceType: "confirmemailaddresschange",
        isMutation: true,
      },
      (init) => this.client.POST("/users/{userId}/email_addresses/{emailAddressToken}/confirmation.json" as never, {
        params: { path: { userId, emailAddressToken } },
        ...init,
      } as never),
      requestOptions,
    );
  }
}
