/**
 * Tags service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { Page, PageReadOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export type Tag = components["schemas"]["Tag"];

export class TagsService extends BaseService {

  /**
   * ListTags
   */
  async list(options?: PaginationOptions, requestOptions?: RequestOptions): Promise<ListResult<Tag>> {
    return this.requestPaginated(
      {
        service: "Tags",
        operation: "ListTags",
        resourceType: "tags",
        isMutation: false,
      },
      (init) => this.client.GET("/tags.json" as never, {
        ...init,
      } as never),
      options,
      requestOptions,
    );
  }

  /**
   * ListTags — one page.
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
  async listPage(options?: PageReadOptions, requestOptions?: RequestOptions): Promise<Page<Tag>> {
    return this.requestPage(
      {
        service: "Tags",
        operation: "ListTags",
        resourceType: "tags",
        isMutation: false,
      },
      (init) => this.client.GET("/tags.json" as never, {
        ...init,
      } as never),
      options?.continuation,
      undefined,
      requestOptions,
    );
  }
}
