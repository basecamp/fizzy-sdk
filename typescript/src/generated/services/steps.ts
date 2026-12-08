/**
 * Steps service for the Fizzy API.
 *
 * @generated from OpenAPI spec - do not edit directly
 * Run `npm run generate` to regenerate.
 */

import { BaseService, type FetchResponse } from "../../services/base.js";
import { ListResult, type PaginationOptions } from "../../pagination.js";
import type { RequestOptions } from "../../request-options.js";
import type { components } from "../schema.js";

export type Step = components["schemas"]["Step"];

export interface CreateStepRequest {
  /** Text content */
  content: string;
  completed?: boolean;
}

export interface UpdateStepRequest {
  /** Text content */
  content?: string;
  completed?: boolean;
}

export class StepsService extends BaseService {

  /**
   * ListSteps
   */
  async list(cardNumber: number, requestOptions?: RequestOptions): Promise<ListResult<Step>> {
    return this.request(
      {
        service: "Steps",
        operation: "ListSteps",
        resourceType: "steps",
        isMutation: false,
      },
      (init) => this.client.GET("/cards/{cardNumber}/steps.json" as never, {
        params: { path: { cardNumber } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * CreateStep
   */
  async create(cardNumber: number, body: CreateStepRequest, requestOptions?: RequestOptions): Promise<Step> {
    return this.request(
      {
        service: "Step",
        operation: "CreateStep",
        resourceType: "step",
        isMutation: true,
      },
      (init) => this.client.POST("/cards/{cardNumber}/steps.json" as never, {
        params: { path: { cardNumber } },
        body: { content: body.content, completed: body.completed } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * DeleteStep
   */
  async delete(cardNumber: number, stepId: string, requestOptions?: RequestOptions): Promise<void> {
    return this.request(
      {
        service: "Step",
        operation: "DeleteStep",
        resourceType: "step",
        isMutation: true,
      },
      (init) => this.client.DELETE("/cards/{cardNumber}/steps/{stepId}" as never, {
        params: { path: { cardNumber, stepId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * GetStep
   */
  async get(cardNumber: number, stepId: string, requestOptions?: RequestOptions): Promise<Step> {
    return this.request(
      {
        service: "Step",
        operation: "GetStep",
        resourceType: "step",
        isMutation: false,
      },
      (init) => this.client.GET("/cards/{cardNumber}/steps/{stepId}" as never, {
        params: { path: { cardNumber, stepId } },
        ...init,
      } as never),
      requestOptions,
    );
  }

  /**
   * Updates a step. Send at least one of content or completed: the controller expects a `step` object, so an empty body is a 400.
   */
  async update(cardNumber: number, stepId: string, body?: UpdateStepRequest, requestOptions?: RequestOptions): Promise<Step> {
    return this.request(
      {
        service: "Step",
        operation: "UpdateStep",
        resourceType: "step",
        isMutation: true,
      },
      (init) => this.client.PATCH("/cards/{cardNumber}/steps/{stepId}" as never, {
        params: { path: { cardNumber, stepId } },
        body: { content: body?.content, completed: body?.completed } as never,
        ...init,
      } as never),
      requestOptions,
    );
  }
}
