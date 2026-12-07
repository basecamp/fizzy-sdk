/**
 * The generator maps `format: date-time` (an instant, kept as the ISO 8601
 * string) and refuses the two wire formats it has no mapping for yet:
 * `format: date` and `x-fizzy-date-or-date-time`. Both refusals run in the
 * first step of `npm run generate` (strip-account-id.ts), before anything is
 * written, and again in generate-services.ts.
 */
import { execFileSync } from "child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { fileURLToPath } from "url";
import { afterAll, describe, expect, it } from "vitest";
import { DATE_OR_DATE_TIME, refuseUnmappedFormats, unmappedFormats } from "../../scripts/wire-formats.js";

const root = fileURLToPath(new URL("../..", import.meta.url));
const openapi = JSON.parse(readFileSync(join(root, "../openapi.json"), "utf-8"));

function doc(member: Record<string, unknown>) {
  return {
    openapi: "3.1.0",
    info: { title: "t", version: "1" },
    paths: {
      "/{accountId}/widgets/{day}": {
        get: {
          operationId: "GetWidget",
          parameters: [{ name: "day", in: "path", required: true, schema: { type: "string" } }],
          responses: { "200": { description: "ok", content: { "application/json": { schema: { $ref: "#/components/schemas/Widget" } } } } },
        },
      },
    },
    components: { schemas: { Widget: { type: "object", properties: { at: member } } } },
  };
}

describe("unmapped wire formats", () => {
  it("accepts openapi.json, whose only temporal format is date-time", () => {
    expect(unmappedFormats(openapi)).toEqual([]);
    const formats = new Set<string>();
    JSON.stringify(openapi, (k, v) => (k === "format" && typeof v === "string" ? (formats.add(v), v) : v));
    expect(formats.has("date-time")).toBe(true);
    expect(formats.has("date")).toBe(false);
    expect(JSON.stringify(openapi)).not.toContain(DATE_OR_DATE_TIME);
  });

  it("accepts format: date-time", () => {
    expect(() => refuseUnmappedFormats(doc({ type: "string", format: "date-time" }))).not.toThrow();
  });

  it("refuses format: date, naming where", () => {
    expect(() => refuseUnmappedFormats(doc({ type: "string", format: "date" }))).toThrow(
      "/components/schemas/Widget/properties/at: format: date has no TypeScript mapping yet; port basecamp-sdk's CalendarDate when Fizzy renders one",
    );
  });

  it("refuses x-fizzy-date-or-date-time, naming where", () => {
    expect(() => refuseUnmappedFormats(doc({ type: "string", [DATE_OR_DATE_TIME]: true }))).toThrow(
      `/components/schemas/Widget/properties/at: ${DATE_OR_DATE_TIME} has no TypeScript mapping yet`,
    );
  });

  it("finds one inline in a parameter, an array's items and a path, not only in components", () => {
    const d = doc({ type: "array", items: { type: "string", format: "date" } }) as any;
    d.paths["/{accountId}/widgets/{day}"].get.parameters[0].schema.format = "date";
    expect(unmappedFormats(d)).toEqual([
      "/paths/~1{accountId}~1widgets~1{day}/get/parameters/0/schema: format: date has no TypeScript mapping yet; port basecamp-sdk's CalendarDate when Fizzy renders one",
      "/components/schemas/Widget/properties/at/items: format: date has no TypeScript mapping yet; port basecamp-sdk's CalendarDate when Fizzy renders one",
    ]);
  });
});

describe("the generate scripts refuse before writing", () => {
  const scratch = mkdtempSync(join(tmpdir(), "fizzy-ts-wire-formats-"));
  afterAll(() => rmSync(scratch, { recursive: true, force: true }));

  function run(script: string, args: string[]): { status: number; output: string } {
    try {
      const out = execFileSync(join(root, "node_modules/.bin/tsx"), [join(root, "scripts", script), ...args], {
        cwd: root,
        encoding: "utf-8",
        stdio: ["ignore", "pipe", "pipe"],
      });
      return { status: 0, output: out };
    } catch (e) {
      const err = e as { status: number; stdout: string; stderr: string };
      return { status: err.status, output: err.stdout + err.stderr };
    }
  }

  it("strip-account-id.ts exits non-zero on format: date and writes nothing", () => {
    const input = join(scratch, "date.json");
    const output = join(scratch, "date-out.json");
    writeFileSync(input, JSON.stringify(doc({ type: "string", format: "date" })));
    const { status, output: text } = run("strip-account-id.ts", [input, output]);
    expect(status).not.toBe(0);
    expect(text).toContain("format: date has no TypeScript mapping yet");
    expect(existsSync(output)).toBe(false);
  });

  it("strip-account-id.ts writes the document when every format maps", () => {
    const input = join(scratch, "instant.json");
    const output = join(scratch, "instant-out.json");
    writeFileSync(input, JSON.stringify(doc({ type: "string", format: "date-time" })));
    expect(run("strip-account-id.ts", [input, output]).status).toBe(0);
    expect(Object.keys(JSON.parse(readFileSync(output, "utf-8")).paths)).toEqual(["/widgets/{day}"]);
  });

  it("generate-services.ts exits non-zero on x-fizzy-date-or-date-time and writes nothing", () => {
    const input = join(scratch, "either.json");
    const outDir = join(scratch, "services");
    writeFileSync(input, JSON.stringify(doc({ type: "string", [DATE_OR_DATE_TIME]: true })));
    const { status, output: text } = run("generate-services.ts", ["--openapi", input, "--output", outDir]);
    expect(status).not.toBe(0);
    expect(text).toContain(`${DATE_OR_DATE_TIME} has no TypeScript mapping yet`);
    expect(existsSync(outDir)).toBe(false);
  });
});
