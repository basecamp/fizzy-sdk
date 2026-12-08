/**
 * Path parameters, each escaped as exactly one path segment: a value carrying
 * "/", "?", "#", "%" or a space stays inside its own segment, and a value that
 * cannot be one segment (empty, ".", "..") is refused before anything is sent.
 * The account id is a path parameter too.
 */
import { describe, it, expect, beforeAll, afterAll, afterEach } from "vitest";
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";
import { createFizzyClient, FizzyError } from "../src/index.js";
import { encodePathSegment, serializePath } from "../src/path-params.js";

const ORIGIN = "https://fizzy.example.test";

const server = setupServer();
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

/** Records every request's path as sent, escapes intact, and answers {}. */
function record(): string[] {
  const paths: string[] = [];
  server.use(
    http.all(`${ORIGIN}/*`, ({ request }) => {
      const path = new URL(request.url).pathname;
      paths.push(path);
      return HttpResponse.json(path.endsWith("cards.json") ? [] : {});
    }),
  );
  return paths;
}

async function refusal(promise: Promise<unknown>): Promise<FizzyError> {
  const error = await promise.then(
    () => undefined,
    (err: unknown) => err,
  );
  expect(error).toBeInstanceOf(FizzyError);
  return error as FizzyError;
}

describe("path parameters", () => {
  const client = () => createFizzyClient({ accessToken: "t", baseUrl: `${ORIGIN}/999` });

  it("escapes each argument as one segment", async () => {
    const paths = record();
    await client().boards.get("1/closure?x#y%z w");
    await client().cards.listColumnCards("b/1", "c 1?");
    expect(paths).toEqual([
      "/999/boards/1%2Fclosure%3Fx%23y%25z%20w",
      "/999/boards/b%2F1/columns/c%201%3F/cards.json",
    ]);
  });

  it("refuses a placeholder the call passes no value for", () => {
    expect(serializePath("/boards/{boardId}", { boardId: "a/b" })).toBe("/boards/a%2Fb");
    expect(() => serializePath("/boards/{boardId}", { boardId: undefined })).toThrow(FizzyError);
    expect(() => serializePath("/boards/{boardId}", {})).toThrow(FizzyError);
  });

  it("refuses a generated call made without its path argument, sending nothing", async () => {
    const paths = record();
    const error = await refusal(client().boards.get(undefined as unknown as string));
    expect(error.code).toBe("usage");
    expect(paths).toEqual([]);
  });

  it("escapes the sub-delimiters encodeURIComponent leaves raw", () => {
    expect(encodePathSegment("a!b'c(d)e*f")).toBe("a%21b%27c%28d%29e%2Af");
    expect(encodePathSegment("é")).toBe("%C3%A9");
  });

  for (const value of ["", ".", ".."]) {
    it(`refuses ${JSON.stringify(value)} before sending anything`, async () => {
      const paths = record();
      const error = await refusal(client().boards.get(value));
      expect(error.code).toBe("usage");
      expect(paths).toEqual([]);
    });
  }

  it("refuses a value with a lone surrogate as a usage error, sending nothing", async () => {
    const paths = record();
    const error = await refusal(client().boards.get("a\uD800b"));
    expect(error.code).toBe("usage");
    expect(paths).toEqual([]);
  });

  it("leaves a literal brace in the caller's base URL as written", async () => {
    const seen: string[] = [];
    const fetch = async (request: Request) => {
      seen.push(new URL(request.url).pathname);
      return new Response("{}", { headers: { "Content-Type": "application/json" } });
    };
    await createFizzyClient({ accessToken: "t", baseUrl: `${ORIGIN}/{tenant}/999`, fetch }).boards.get("4/2");
    expect(seen).toEqual(["/%7Btenant%7D/999/boards/4%2F2"]);
  });

  it("fills the operation's parameter after an unmatched brace in the base URL", async () => {
    const seen: string[] = [];
    const fetch = async (request: Request) => {
      seen.push(new URL(request.url).pathname);
      return new Response("{}", { headers: { "Content-Type": "application/json" } });
    };
    await createFizzyClient({ accessToken: "t", baseUrl: `${ORIGIN}/{tenant/999`, fetch }).boards.get("4/2");
    expect(seen).toEqual(["/%7Btenant/999/boards/4%2F2"]);
  });

  it("leaves a base URL brace naming one of the operation's parameters as written", async () => {
    const seen: string[] = [];
    const fetch = async (request: Request) => {
      seen.push(new URL(request.url).pathname);
      return new Response("{}", { headers: { "Content-Type": "application/json" } });
    };
    await createFizzyClient({ accessToken: "t", baseUrl: `${ORIGIN}/{{boardId}}/999/`, fetch }).boards.get("4/2");
    expect(seen).toEqual(["/%7B%7BboardId%7D%7D/999/boards/4%2F2"]);
  });

  it("refuses a page read's empty argument before sending anything", async () => {
    const paths = record();
    const error = await refusal(client().cards.listColumnCardsPage("b1", ""));
    expect(error.code).toBe("usage");
    expect(paths).toEqual([]);
  });
});

describe("the account id", () => {
  it("is escaped into the base URL's account segment", () => {
    // forAccount and accountId build on the default origin; the request is
    // never sent, only its URL is read through the raw client's base URL.
    const seen: string[] = [];
    const fetch = async (request: Request) => {
      seen.push(new URL(request.url).pathname);
      return new Response("{}", { headers: { "Content-Type": "application/json" } });
    };
    const scoped = createFizzyClient({ accessToken: "t", accountId: "9/9 x", fetch });
    return scoped.boards.get("42").then(() => {
      expect(seen).toEqual(["/9%2F9%20x/boards/42"]);
    });
  });

  it("is escaped by forAccount", async () => {
    const seen: string[] = [];
    const fetch = async (request: Request) => {
      seen.push(new URL(request.url).pathname);
      return new Response("{}", { headers: { "Content-Type": "application/json" } });
    };
    await createFizzyClient({ accessToken: "t", accountId: "1", fetch }).forAccount("a?b").boards.get("42");
    expect(seen).toEqual(["/a%3Fb/boards/42"]);
  });

  for (const value of ["", ".", ".."]) {
    it(`refuses ${JSON.stringify(value)} as an account id`, () => {
      expect(() => createFizzyClient({ accessToken: "t", accountId: value })).toThrow(FizzyError);
      expect(() => createFizzyClient({ accessToken: "t", accountId: "1" }).forAccount(value)).toThrow(FizzyError);
    });
  }
});
