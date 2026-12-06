/**
 * patch-open-enums.ts: widens each open enum's union in schema.d.ts and emits
 * enums.ts, and refuses an enum it cannot open.
 */
import { describe, expect, it } from "vitest";
import { enumKey, openEnums } from "../../scripts/patch-open-enums.js";

const dts = [
  "export interface components {",
  "    schemas: {",
  "        Widget: {",
  "            status: components[\"schemas\"][\"WidgetStatus\"];",
  "        };",
  "        WidgetStatus: \"in_progress\" | \"done\";",
  "    };",
  "}",
  "",
].join("\n");

const open = (values: unknown[], extra: Record<string, unknown> = {}) => ({
  type: "string",
  description: "Where a widget is.\nOpen: any string.",
  enum: values,
  "x-fizzy-open-enum": true,
  ...extra,
});

describe("openEnums", () => {
  it("widens the union and emits a value object and a type", () => {
    const out = openEnums(dts, { components: { schemas: { WidgetStatus: open(["in_progress", "done"]), Widget: { type: "object" } } } });
    expect(out.names).toEqual(["WidgetStatus"]);
    expect(out.schemaDts).toContain('        WidgetStatus: "in_progress" | "done" | (string & {});\n');
    expect(out.schemaDts).not.toContain('        WidgetStatus: "in_progress" | "done";\n');
    expect(out.enumsTs).toContain([
      "/**",
      " * Where a widget is.",
      " * Open: any string.",
      " */",
      "export const WidgetStatus = {",
      '  InProgress: "in_progress",',
      '  Done: "done",',
      "} as const;",
      "/** A known WidgetStatus value, or one Fizzy added since: any string. */",
      'export type WidgetStatus = components["schemas"]["WidgetStatus"];',
    ].join("\n"));
  });

  it("refuses an enum not marked open", () => {
    expect(() => openEnums(dts, { components: { schemas: { WidgetStatus: open(["in_progress", "done"], { "x-fizzy-open-enum": undefined }) } } }))
      .toThrow("enum WidgetStatus is not marked x-fizzy-open-enum: true");
  });

  it("refuses a non-string enum", () => {
    expect(() => openEnums(dts, { components: { schemas: { WidgetStatus: open([1, 2], { type: "integer" }) } } }))
      .toThrow("enum WidgetStatus: only string enums are supported");
  });

  it("refuses two values that spell one key", () => {
    const twice = dts.replace('"in_progress" | "done"', '"in_progress" | "in-progress"');
    expect(() => openEnums(twice, { components: { schemas: { WidgetStatus: open(["in_progress", "in-progress"]) } } }))
      .toThrow("enum WidgetStatus: values spell the same key: InProgress");
  });

  it("refuses when the closed union is not in schema.d.ts exactly once", () => {
    expect(() => openEnums(dts, { components: { schemas: { WidgetStatus: open(["in_progress", "done", "new"]) } } }))
      .toThrow("expected exactly one closed union for WidgetStatus in schema.d.ts, found 0");
    expect(() => openEnums(dts + dts, { components: { schemas: { WidgetStatus: open(["in_progress", "done"]) } } }))
      .toThrow("found 2");
  });

  it("spells keys from the value's words", () => {
    expect(enumKey("every_few_hours")).toBe("EveryFewHours");
    expect(enumKey("access_only")).toBe("AccessOnly");
    expect(enumKey("Kanban::Card")).toBe("KanbanCard");
    expect(enumKey("2fa")).toBe("V2fa");
  });
});
