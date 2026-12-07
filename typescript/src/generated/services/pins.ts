/**
 * Pins service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export class PinsService extends BaseService {

  /**
   * ListPins
   */
  async list(requestOptions?: RequestOptions): Promise<ListResult<components["schemas"]["Card"]>> {
    return this.request(
      {
        service: "Pins",
        operation: "ListPins",
        resourceType: "pins",
        isMutation: false,
      },
      (init) => this.client.GET("/my/pins.json" as never, {
        ...init,
      } as never),
      requestOptions,
    );
  }
}
