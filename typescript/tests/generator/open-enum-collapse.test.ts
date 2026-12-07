/**
 * The open-enum collapse every TypeScript generator step reads openapi.json
 * through, held to the shared contract conformance/open-enum-collapse.json.
 */
import { readFileSync } from "fs";
import { describe, expect, it } from "vitest";
import { collapseOpenEnum, collapseOpenEnums, OPEN_ENUM } from "../../scripts/open-enum-collapse.js";

const contract = JSON.parse(
  readFileSync(new URL("../../../conformance/open-enum-collapse.json", import.meta.url), "utf-8"),
);

describe("open-enum collapse", () => {
  it("reads the anyOf wrapper back as one enum, key order included", () => {
    const out = collapseOpenEnums(contract.wrapped);
    expect(JSON.stringify(out)).toBe(JSON.stringify(contract.collapsed));
  });

  it("does not modify its input", () => {
    const before = JSON.stringify(contract.wrapped);
    collapseOpenEnums(contract.wrapped);
    expect(JSON.stringify(contract.wrapped)).toBe(before);
  });

  it("leaves the collapsed form as it is", () => {
    expect(JSON.stringify(collapseOpenEnums(contract.collapsed))).toBe(JSON.stringify(contract.collapsed));
  });

  it("covers every refused shape in the contract", () => {
    expect(contract.refused.length).toBe(8);
  });

  for (const { why, schema } of contract.refused as { why: string; schema: Record<string, unknown> }[]) {
    it(`refuses: ${why}`, () => {
      expect(() => collapseOpenEnum("Bad", schema)).toThrow(/Bad/);
      expect(() => collapseOpenEnums({ components: { schemas: { Bad: schema } } })).toThrow(/Bad/);
    });
  }

  it("reads every open enum in openapi.json", () => {
    const spec = JSON.parse(readFileSync(new URL("../../../openapi.json", import.meta.url), "utf-8"));
    const out = collapseOpenEnums(spec);
    const open = Object.entries(out.components.schemas as Record<string, Record<string, unknown>>)
      .filter(([, s]) => s[OPEN_ENUM] === true);
    expect(open.map(([n]) => n).sort()).toEqual([
      "AccessTokenPermission",
      "BoardInvolvement",
      "BundleEmailFrequency",
      "CardStatus",
      "ExportStatus",
      "UserRole",
      "WebhookDeliveryState",
    ]);
    for (const [, s] of open) {
      expect(s.anyOf).toBeUndefined();
      expect(s.type).toBe("string");
      expect(Array.isArray(s.enum)).toBe(true);
    }
  });

  it("is what the committed openapi-stripped.json carries", () => {
    const stripped = JSON.parse(readFileSync(new URL("../../src/generated/openapi-stripped.json", import.meta.url), "utf-8"));
    const wrapped = Object.entries(stripped.components.schemas as Record<string, Record<string, unknown>>)
      .filter(([, s]) => "anyOf" in s);
    expect(wrapped).toEqual([]);
    expect(stripped.components.schemas.CardStatus.enum).toEqual(["drafted", "published"]);
  });
});
