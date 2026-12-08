/**
 * The service generator's x-fizzy-no-content-success: an operation that may
 * also succeed with 204 and no body resolves to its entity or undefined, and
 * says when in its doc comment. Operations without the extension are emitted
 * as before.
 */
import { readFileSync } from "fs";
import { describe, it, expect } from "vitest";
import {
  generateServiceFile,
  parseOperation,
  type Operation,
  type ParsedOperation,
  type ServiceDefinition,
} from "../../scripts/generate-services.js";

function operation(overrides: Partial<Operation> = {}): Operation {
  return {
    operationId: "UpdateWidget",
    description: "Updates a widget.",
    tags: ["Widgets"],
    parameters: [{ name: "widgetId", in: "path", required: true, schema: { type: "string" } }],
    responses: {
      "200": {
        description: "UpdateWidget 200 response",
        content: { "application/json": { schema: { $ref: "#/components/schemas/Widget" } } },
      },
    },
    "x-fizzy-no-content-success": { when: "the update hides the widget from the caller" },
    ...overrides,
  };
}

function service(operations: ParsedOperation[]): ServiceDefinition {
  return { name: "Widgets", className: "WidgetsService", description: "Widgets", operations, types: new Map() };
}

describe("x-fizzy-no-content-success", () => {
  it("makes the result optional and says when it is absent", () => {
    const parsed = parseOperation("/widgets/{widgetId}", "patch", operation());
    expect(parsed.noContentSuccessWhen).toBe("the update hides the widget from the caller");
    const source = generateServiceFile(service([parsed]));
    expect(source).toContain(
      'async updateWidget(widgetId: string, requestOptions?: RequestOptions): Promise<components["schemas"]["Widget"] | undefined> {',
    );
    expect(source).toContain(
      "   * Updates a widget.\n   *\n   * Returns no widget (undefined) when the update hides the widget from the caller.\n   */",
    );
    expect(source).toContain("return this.requestOrNoContent(");
    expect(source).not.toContain("return this.request(");
  });

  it("leaves an operation without it as it was", () => {
    const parsed = parseOperation("/widgets/{widgetId}", "patch", operation({ "x-fizzy-no-content-success": undefined }));
    expect(parsed).not.toHaveProperty("noContentSuccessWhen");
    const source = generateServiceFile(service([parsed]));
    expect(source).toContain('Promise<components["schemas"]["Widget"]> {');
    expect(source).not.toContain("| undefined>");
    expect(source).not.toContain("Returns no");
    expect(source).toContain("return this.request(");
    expect(source).not.toContain("requestOrNoContent");
  });

  it("refuses it on an operation with no single entity to make optional", () => {
    expect(() => parseOperation("/widgets/{widgetId}", "delete", operation({ responses: { "204": { description: "No content" } } })))
      .toThrow(/UpdateWidget: x-fizzy-no-content-success needs a single-entity response/);
    expect(() => parseOperation("/widgets", "get", operation({
      responses: {
        "200": {
          description: "list",
          content: { "application/json": { schema: { type: "array", items: { $ref: "#/components/schemas/Widget" } } } },
        },
      },
    }))).toThrow(/single-entity response/);
  });

  it("refuses it without a when", () => {
    expect(() => parseOperation("/widgets/{widgetId}", "patch", operation({ "x-fizzy-no-content-success": { when: " " } })))
      .toThrow(/needs a non-empty "when"/);
  });

  it("is what the generated BoardsService.update carries, from the spec", () => {
    const spec = JSON.parse(readFileSync(new URL("../../src/generated/openapi-stripped.json", import.meta.url), "utf-8"));
    const carrying = Object.values(spec.paths as Record<string, Record<string, Operation>>)
      .flatMap((item) => Object.values(item))
      .filter((op) => op && typeof op === "object" && "x-fizzy-no-content-success" in op)
      .map((op) => op.operationId);
    expect(carrying).toEqual(["UpdateBoard"]);
    const boards = readFileSync(new URL("../../src/generated/services/boards.ts", import.meta.url), "utf-8");
    expect(boards).toContain("Promise<Board | undefined>");
    expect(boards).toContain("Returns no board (undefined) when the update removes the caller's own access to the board.");
    expect(boards.match(/\| undefined>/g)).toHaveLength(1);
  });
});
