/**
 * The service generator's page siblings: emitted for every Link-paginated
 * array operation, and refused when a sibling's name collides with anything
 * else the service declares.
 */
import { describe, it, expect } from "vitest";
import {
  assertNoPageSiblingCollisions,
  generateServiceFile,
  hasPageSibling,
  type ParsedOperation,
  type ServiceDefinition,
} from "../../scripts/generate-services.js";

function op(overrides: Partial<ParsedOperation>): ParsedOperation {
  return {
    operationId: "ListWidgets",
    methodName: "list",
    httpMethod: "GET",
    path: "/widgets.json",
    description: "ListWidgets",
    pathParams: [],
    queryParams: [],
    bodyProperties: [],
    bodyRequired: false,
    responseSchemaRef: "Widget",
    returnsArray: true,
    returnsVoid: false,
    isMutation: false,
    resourceType: "widgets",
    hasPagination: true,
    paginationStyle: "link",
    ...overrides,
  };
}

function service(operations: ParsedOperation[]): ServiceDefinition {
  return { name: "Widgets", className: "WidgetsService", description: "Widgets", operations, types: new Map() };
}

describe("page sibling emission", () => {
  it("emits a sibling after its walking method, with the walk's first request and operation", () => {
    const source = generateServiceFile(service([
      op({ pathParams: [{ name: "boardId", type: "string" }], path: "/boards/{boardId}/widgets.json" }),
    ]));

    expect(source).toContain('import type { Page, PageReadOptions } from "../../pagination.js";');
    expect(source).toMatch(/async list\(boardId: string, options\?: PaginationOptions, requestOptions\?: RequestOptions\)[\s\S]*async listPage\(boardId: string, options\?: PageReadOptions, requestOptions\?: RequestOptions\)/);
    expect(source).toContain('import type { RequestOptions } from "../../request-options.js";');
    const sibling = source.slice(source.indexOf("async listPage("));
    expect(sibling).toContain("return this.requestPage(");
    expect(sibling).toContain('operation: "ListWidgets"');
    expect(sibling).toContain('(init) => this.client.GET("/boards/{boardId}/widgets.json" as never');
    expect(sibling).toContain("      ...init,\n");
    expect(sibling).toContain("options?.continuation,");
    const walk = source.slice(source.indexOf("async list("), source.indexOf("async listPage("));
    // The walk's closure takes its init too (the request options' binder and signal).
    expect(walk).toContain('(init) => this.client.GET("/boards/{boardId}/widgets.json" as never');
    expect(walk).toContain("      ...init,\n");
    expect(walk).toContain("      options,\n      requestOptions,\n    );");
    expect(sibling).toContain("      requestOptions,\n    );");
    expect(sibling).not.toContain("maxItems");
  });

  it("derives the sibling's options from the walk's, less maxItems", () => {
    const source = generateServiceFile(service([
      op({ queryParams: [{ name: "sorted_by", type: "string", required: false }] }),
    ]));

    expect(source).toContain(
      'export interface ListPageWidgetsOptions extends Omit<ListWidgetsOptions, "maxItems">, PageReadOptions {}',
    );
    expect(source).toContain("async listPage(options?: ListPageWidgetsOptions, requestOptions?: RequestOptions): Promise<Page<");
  });

  it("makes the walk's required query parameters optional on the sibling, and hands them to requestPage", () => {
    const source = generateServiceFile(service([
      op({
        queryParams: [
          { name: "search_term", type: "string", required: true },
          { name: "sorted_by", type: "string", required: false },
        ],
      }),
    ]));

    // The walk keeps its required parameter.
    expect(source).toContain("export interface ListWidgetsOptions extends PaginationOptions {\n  searchTerm: string;\n  sortedBy?: string;\n}");
    // The sibling's is optional, whatever its name.
    expect(source).toContain(
      'export interface ListPageWidgetsOptions extends Omit<ListWidgetsOptions, "maxItems" | "searchTerm">, PageReadOptions {\n'
        + "  /** Required without a continuation; ignored with one. */\n"
        + "  searchTerm?: string;\n}",
    );
    const sibling = source.slice(source.indexOf("async listPage("));
    expect(sibling).toContain('      options?.continuation,\n      { "search_term": options?.searchTerm },\n      requestOptions,\n    );');
    const docs = source.slice(source.lastIndexOf("/**", source.indexOf("async listPage(")), source.indexOf("async listPage("));
    expect(docs).toContain("`searchTerm` is needed only without a continuation.");
    expect(docs).toContain("or for a first page missing a required query parameter");
    const walk = source.slice(source.indexOf("async list("), source.indexOf("async listPage("));
    expect(walk).toContain("      options,\n      requestOptions,\n    );");
  });

  it("passes no required query parameters when the walk has none, and documents the path check", () => {
    const source = generateServiceFile(service([
      op({ pathParams: [{ name: "boardId", type: "string" }], path: "/boards/{boardId}/widgets.json" }),
    ]));

    const sibling = source.slice(source.indexOf("async listPage("));
    expect(sibling).toContain("      options?.continuation,\n      undefined,\n      requestOptions,\n    );");
    const docs = source.slice(source.lastIndexOf("/**", source.indexOf("async listPage(")), source.indexOf("async listPage("));
    expect(docs).toContain("a continuation whose path is\n   * not the one they build is refused.");
    expect(docs).toContain("the one this call's path parameters build");
    expect(docs).not.toContain("needed only without a continuation");
  });

  it("emits no sibling for an unpaginated or non-Link operation", () => {
    expect(hasPageSibling(op({ hasPagination: false, paginationStyle: undefined }))).toBe(false);
    expect(hasPageSibling(op({ paginationStyle: "offset" }))).toBe(false);
    const source = generateServiceFile(service([op({ hasPagination: false, paginationStyle: undefined })]));
    expect(source).not.toContain("listPage");
    expect(source).not.toContain("PageReadOptions");
  });

  it("refuses a Link-paginated operation that does not return an array", () => {
    expect(() => generateServiceFile(service([op({ returnsArray: false })]))).toThrow(/does not return an array/);
  });
});

describe("page sibling collisions", () => {
  const existing = op({
    operationId: "ListPageWidgets",
    methodName: "listPage",
    hasPagination: false,
    paginationStyle: undefined,
  });

  it.each([
    ["the walk first", [op({}), existing]],
    ["the existing method first", [existing, op({})]],
  ])("refuses a sibling named like another method, %s", (_label, operations) => {
    expect(() => assertNoPageSiblingCollisions(service(operations))).toThrow(/listPage collides with the method of ListPageWidgets/);
    expect(() => generateServiceFile(service(operations))).toThrow(/collides/);
  });

  it("refuses a sibling options type named like a type the service already declares", () => {
    const walk = op({ queryParams: [{ name: "q", type: "string", required: false }] });
    const declared: ServiceDefinition = {
      ...service([walk]),
      types: new Map([["ListPageWidgetsOptions", { name: "ListPageWidgetsOptions", schemaRef: "ListPageWidgetsOptions" }]]),
    };

    expect(() => assertNoPageSiblingCollisions(declared)).toThrow(/ListPageWidgetsOptions collides with the entity type/);
  });

  it("refuses two siblings with the same name", () => {
    const a = op({});
    const b = op({ operationId: "ListOtherWidgets", path: "/other.json" });

    expect(() => assertNoPageSiblingCollisions(service([a, b]))).toThrow(/collides/);
  });

  it("accepts a service without collisions", () => {
    expect(() => assertNoPageSiblingCollisions(service([op({})]))).not.toThrow();
  });
});
