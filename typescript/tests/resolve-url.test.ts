import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { createFizzyClient, FizzyError } from "../src/index.js";

interface Vector {
  name: string;
  url: string;
  base_url?: string;
  account_id?: string;
  origins?: string[];
  expect: {
    outcome: string;
    account_id?: string;
    kind?: string;
    operation?: string;
    params?: [string, number | string][];
    anchor?: string;
  };
  /** Replaces expect for TypeScript alone, past Number.MAX_SAFE_INTEGER. */
  expect_typescript?: Vector["expect"];
}

const vectors = JSON.parse(
  readFileSync(new URL("../../conformance/vectors/url-resolution.json", import.meta.url), "utf8"),
) as { defaults: { base_url: string; account_id: string }; cases: Vector[] };

// The TypeScript client carries its account as the base URL's path, so a
// vector's base_url and account_id make one client.
function clientFor(v: Vector) {
  const base = v.base_url ?? vectors.defaults.base_url;
  const account = v.account_id ?? vectors.defaults.account_id;
  return createFizzyClient({ accessToken: "test", baseUrl: `${base}/${account}` });
}

// The expected result exactly: absent fields are absent, and a param's value
// keeps its JSON type (a number for an integer label, a string for an id).
function expected(e: Vector["expect"]): Record<string, unknown> {
  return {
    outcome: e.outcome,
    ...(e.account_id !== undefined ? { accountId: e.account_id } : {}),
    ...(e.outcome === "resource"
      ? {
          kind: e.kind,
          operation: e.operation,
          params: (e.params ?? []).map(([name, value]) => ({ name, value })),
        }
      : {}),
    ...(e.anchor !== undefined ? { anchor: e.anchor } : {}),
  };
}

describe("resolveUrl conformance vectors", () => {
  it("reads a card number up to Number.MAX_SAFE_INTEGER, and none past it", () => {
    const client = createFizzyClient({ accessToken: "test", baseUrl: "https://app.fizzy.do/1234567" });
    expect(client.resolveUrl("https://app.fizzy.do/1234567/cards/9007199254740991")).toMatchObject({
      outcome: "resource",
      params: [{ name: "cardNumber", value: Number.MAX_SAFE_INTEGER }],
    });
    // 2^53 would round to itself, and 2^53 + 1 to 2^53: neither is read.
    for (const n of ["9007199254740992", "9007199254740993"]) {
      expect(client.resolveUrl(`https://app.fizzy.do/1234567/cards/${n}`)).toStrictEqual({ outcome: "unrecognized", accountId: "1234567" });
    }
  });

  it("only TypeScript's overrides are past Number.MAX_SAFE_INTEGER", () => {
    for (const v of vectors.cases.filter((c) => c.expect_typescript)) {
      expect(BigInt(v.url.split("/").pop()!)).toBeGreaterThan(BigInt(Number.MAX_SAFE_INTEGER));
    }
  });

  it("has cases", () => {
    expect(vectors.cases.length).toBeGreaterThan(0);
  });

  for (const raw of vectors.cases) {
    const v = raw.expect_typescript ? { ...raw, expect: raw.expect_typescript } : raw;
    it(v.name, () => {
      const client = clientFor(v);
      const call = () => client.resolveUrl(v.url, v.origins ? { origins: v.origins } : undefined);
      if (v.expect.outcome === "origins_error") {
        let error: unknown;
        try {
          call();
        } catch (e) {
          error = e;
        }
        expect(error).toBeInstanceOf(FizzyError);
        expect((error as FizzyError).code).toBe("usage");
        return;
      }
      expect(call()).toStrictEqual(expected(v.expect));
    });
  }
});

describe("resolveUrl binding", () => {
  const card = "https://app.fizzy.do/1234567/cards/42";

  it("resolves against a forAccount client", () => {
    const client = createFizzyClient({ accessToken: "t" }).forAccount("1234567");
    expect(client.resolveUrl(card)).toMatchObject({ outcome: "resource", kind: "Card" });
  });

  it("names no account on an unscoped client", () => {
    const client = createFizzyClient({ accessToken: "t" });
    expect(client.resolveUrl(card)).toStrictEqual({ outcome: "other_account", accountId: "1234567" });
  });

  it("follows the base URL's account, which requests use, over accountId", () => {
    const client = createFizzyClient({ accessToken: "t", accountId: "1", baseUrl: "https://app.fizzy.do/1234567" });
    expect(client.resolveUrl(card)).toMatchObject({ outcome: "resource", accountId: "1234567" });
    expect(client.resolveUrl("https://app.fizzy.do/1/cards/42")).toStrictEqual({ outcome: "other_account", accountId: "1" });
  });

  it("keeps a self-hosted client's origin through an other_account handoff to forAccount", () => {
    const client = createFizzyClient({ accessToken: "t", baseUrl: "https://fizzy.example.com/123" });
    const link = "https://fizzy.example.com/456/cards/42";
    const first = client.resolveUrl(link);
    expect(first).toStrictEqual({ outcome: "other_account", accountId: "456" });
    const other = client.forAccount("456");
    expect(other.resolveUrl(link)).toMatchObject({ outcome: "resource", accountId: "456", kind: "Card" });
  });

  it("binds the account of a base URL with an upper-case scheme, which requests use", () => {
    const client = createFizzyClient({ accessToken: "t", baseUrl: "HTTPS://app.fizzy.do/123" });
    expect(client.resolveUrl("https://app.fizzy.do/123/cards/42")).toMatchObject({ outcome: "resource", accountId: "123" });
  });

  it("names no account for a base URL with a query, which builds no table path", () => {
    for (const baseUrl of ["https://app.fizzy.do/123?view=1", "https://app.fizzy.do/123?", "https://app.fizzy.do/123#", "https://app.fizzy.do/123\\", "https://app.fizzy.do/123 "]) {
      const client = createFizzyClient({ accessToken: "t", baseUrl });
      expect(client.resolveUrl("https://app.fizzy.do/123/cards/42"), baseUrl).toStrictEqual({ outcome: "other_account", accountId: "123" });
    }
  });

  it("reads a non-string url as invalid and refuses non-array origins", () => {
    const client = createFizzyClient({ accessToken: "t", baseUrl: "https://app.fizzy.do/1234567" });
    expect(client.resolveUrl(null as unknown as string)).toStrictEqual({ outcome: "invalid" });
    expect(() => client.resolveUrl(card, { origins: "https://x.example" as unknown as string[] })).toThrow(FizzyError);
  });
});
