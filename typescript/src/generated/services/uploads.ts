/**
 * Uploads service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export type DirectUpload = components["schemas"]["DirectUpload"];

export interface CreateDirectUploadRequest {
  blob: components["schemas"]["DirectUploadBlob"];
}

export class UploadsService extends BaseService {

  /**
   * CreateDirectUpload
   */
  async createDirect(body: CreateDirectUploadRequest, requestOptions?: RequestOptions): Promise<DirectUpload> {
    return this.request(
      {
        service: "Direct upload",
        operation: "CreateDirectUpload",
        resourceType: "direct_upload",
        isMutation: true,
      },
      (init) => this.client.POST("/rails/active_storage/direct_uploads" as never, {
        body: { blob: body.blob } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }
}
