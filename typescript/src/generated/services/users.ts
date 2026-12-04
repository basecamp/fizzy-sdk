/**
 * Users service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { Page, PageReadOptions } from "../../pagination.js";
import type { components } from "../schema.js";

export type User = components["schemas"]["User"];

export interface UpdateUserRequest {
  /** Required: the controller expects a `user` object, so an empty body is a 400. */
  name: string;
}

export interface RequestEmailAddressChangeRequest {
  emailAddress: string;
}

export class UsersService extends BaseService {

  /**
   * ListUsers
   */
  async list(options?: PaginationOptions): Promise<ListResult<User>> {
    return this.requestPaginated(
      {
        service: "Users",
        operation: "ListUsers",
        resourceType: "users",
        isMutation: false,
      },
      () => this.client.GET("/users.json" as never, {
      } as never),
      options,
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
  async listPage(options?: PageReadOptions): Promise<Page<User>> {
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
    );
  }

  /**
   * DeactivateUser
   */
  async deactivate(userId: string): Promise<void> {
    return this.request(
      {
        service: "User",
        operation: "DeactivateUser",
        resourceType: "user",
        isMutation: true,
      },
      () => this.client.DELETE("/users/{userId}" as never, {
        params: { path: { userId } },
      } as never),
    );
  }

  /**
   * GetUser
   */
  async get(userId: string): Promise<User> {
    return this.request(
      {
        service: "User",
        operation: "GetUser",
        resourceType: "user",
        isMutation: false,
      },
      () => this.client.GET("/users/{userId}" as never, {
        params: { path: { userId } },
      } as never),
    );
  }

  /**
   * UpdateUser
   */
  async update(userId: string, body: UpdateUserRequest): Promise<User> {
    return this.request(
      {
        service: "User",
        operation: "UpdateUser",
        resourceType: "user",
        isMutation: true,
      },
      () => this.client.PATCH("/users/{userId}" as never, {
        params: { path: { userId } },
        body: { name: body.name } as never,
      } as never),
    );
  }

  /**
   * CreateUserDataExport
   */
  async createUserDataExport(userId: string): Promise<components["schemas"]["DataExport"]> {
    return this.request(
      {
        service: "User data export",
        operation: "CreateUserDataExport",
        resourceType: "user_data_export",
        isMutation: true,
      },
      () => this.client.POST("/users/{userId}/data_exports.json" as never, {
        params: { path: { userId } },
      } as never),
    );
  }

  /**
   * GetUserDataExport
   */
  async userDataExport(userId: string, exportId: string): Promise<components["schemas"]["DataExport"]> {
    return this.request(
      {
        service: "User data export",
        operation: "GetUserDataExport",
        resourceType: "user_data_export",
        isMutation: false,
      },
      () => this.client.GET("/users/{userId}/data_exports/{exportId}" as never, {
        params: { path: { userId, exportId } },
      } as never),
    );
  }

  /**
   * RequestEmailAddressChange
   */
  async requestEmailAddressChange(userId: string, body: RequestEmailAddressChangeRequest): Promise<void> {
    return this.request(
      {
        service: "Requestemailaddresschange",
        operation: "RequestEmailAddressChange",
        resourceType: "requestemailaddresschange",
        isMutation: true,
      },
      () => this.client.POST("/users/{userId}/email_addresses.json" as never, {
        params: { path: { userId } },
        body: { email_address: body.emailAddress } as never,
      } as never),
    );
  }

  /**
   * ConfirmEmailAddressChange
   */
  async confirmEmailAddressChange(userId: string, emailAddressToken: string): Promise<void> {
    return this.request(
      {
        service: "Confirmemailaddresschange",
        operation: "ConfirmEmailAddressChange",
        resourceType: "confirmemailaddresschange",
        isMutation: true,
      },
      () => this.client.POST("/users/{userId}/email_addresses/{emailAddressToken}/confirmation.json" as never, {
        params: { path: { userId, emailAddressToken } },
      } as never),
    );
  }
}
