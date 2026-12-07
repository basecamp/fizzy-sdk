#!/usr/bin/env npx tsx
/**
 * Post-processes OpenAPI spec to remove {accountId} from paths.
 *
 * The Fizzy API includes accountId in URL paths, but the SDK's baseUrl
 * already includes the account ID, so we strip it from paths.
 *
 * Usage: npx tsx scripts/strip-account-id.ts <input.json> <output.json>
 */

import * as fs from "fs";
import * as path from "path";
import { collapseOpenEnums } from "./open-enum-collapse.js";
import { refuseUnmappedFormats } from "./wire-formats.js";

interface OpenAPISpec {
  openapi: string;
  info: Record<string, unknown>;
  paths: Record<string, PathItem>;
  components: Record<string, unknown>;
  [key: string]: unknown;
}

interface PathItem {
  [method: string]: Operation | undefined;
}

interface Operation {
  parameters?: Parameter[];
  [key: string]: unknown;
}

interface Parameter {
  name: string;
  in: string;
  [key: string]: unknown;
}

function stripAccountId(spec: OpenAPISpec): OpenAPISpec {
  const newPaths: Record<string, PathItem> = {};

  for (const [pathKey, pathItem] of Object.entries(spec.paths)) {
    const newPathKey = pathKey.replace(/^\/{accountId}/, "");

    const newPathItem: PathItem = {};
    for (const [method, operation] of Object.entries(pathItem)) {
      if (!operation || typeof operation !== "object") {
        newPathItem[method] = operation;
        continue;
      }

      const newOperation = { ...operation };
      if (Array.isArray(newOperation.parameters)) {
        newOperation.parameters = newOperation.parameters.filter(
          (p: Parameter) => !(p.name === "accountId" && p.in === "path")
        );
      }

      newPathItem[method] = newOperation;
    }

    newPaths[newPathKey] = newPathItem;
  }

  return {
    ...spec,
    paths: newPaths,
  };
}

function main() {
  const args = process.argv.slice(2);

  if (args.length < 2) {
    console.error("Usage: npx tsx scripts/strip-account-id.ts <input.json> <output.json>");
    process.exit(1);
  }

  const inputPath = path.resolve(args[0]!);
  const outputPath = path.resolve(args[1]!);

  if (!fs.existsSync(inputPath)) {
    console.error(`Error: Input file not found: ${inputPath}`);
    process.exit(1);
  }

  // Every later step, and openapi-typescript, reads the open enums as one enum
  // (scripts/open-enum-collapse.ts). Both checks run before the first write, so
  // a refused document leaves the generated files as they were.
  let spec: OpenAPISpec;
  try {
    spec = collapseOpenEnums(JSON.parse(fs.readFileSync(inputPath, "utf-8")) as OpenAPISpec);
    refuseUnmappedFormats(spec);
  } catch (e) {
    console.error(`ERROR: strip-account-id.ts: ${(e as Error).message}`);
    process.exit(1);
  }
  const stripped = stripAccountId(spec);

  fs.writeFileSync(outputPath, JSON.stringify(stripped, null, 2));
  console.log(`Stripped {accountId} from ${Object.keys(spec.paths).length} paths`);
  console.log(`Output written to ${outputPath}`);
}

main();
