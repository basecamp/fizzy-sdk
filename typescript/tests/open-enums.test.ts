/**
 * Open enums and instants on the wire.
 *
 * Expectations come from openapi.json (through the generators' collapse), never
 * from the generated constants, so a generator that dropped a value or spelled
 * two values as one key fails here. Values stay the strings a read returns: an
 * unknown one reads and re-sends as sent, and instants are never parsed.
 */
import { afterAll, afterEach, beforeAll, describe, expect, it } from "vitest";
import { readFileSync } from "fs";
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";
import { createFizzyClient, type FizzyClient } from "../src/index.js";
import * as enums from "../src/generated/enums.js";
import * as root from "../src/index.js";
import { enumKey } from "../scripts/patch-open-enums.js";
import { collapseOpenEnums } from "../scripts/open-enum-collapse.js";

const BASE_URL = "http://localhost:9878/999";
const openapi = collapseOpenEnums(JSON.parse(readFileSync(new URL("../../openapi.json", import.meta.url), "utf-8")));
const schemas: Record<string, { enum?: string[] }> = openapi.components.schemas;
const specEnums = Object.entries(schemas).filter(([, s]) => Array.isArray(s.enum)) as [string, { enum: string[] }][];
const schemaDts = readFileSync(new URL("../src/generated/schema.d.ts", import.meta.url), "utf-8");
const constants = enums as unknown as Record<string, Record<string, string>>;

const server = setupServer();
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

function client(): FizzyClient {
  return createFizzyClient({ accessToken: "token", baseUrl: BASE_URL, enableRetry: false });
}

describe("open enum constants", () => {
  it("covers the seven open enums the spec declares", () => {
    expect(specEnums.map(([name]) => name).sort()).toEqual([
      "AccessTokenPermission",
      "BoardInvolvement",
      "BundleEmailFrequency",
      "CardStatus",
      "ExportStatus",
      "UserRole",
      "WebhookDeliveryState",
    ]);
    expect(Object.keys(enums).sort()).toEqual(specEnums.map(([name]) => name).sort());
  });

  it.each(specEnums)("%s: one distinct key per spec value, exported from the package root", (name, schema) => {
    const values = constants[name]!;
    expect(Object.values(values)).toEqual(schema.enum);
    expect(new Set(Object.keys(values)).size).toBe(schema.enum.length);
    for (const [key, value] of Object.entries(values)) {
      expect(key).toMatch(/^[A-Z][A-Za-z0-9]*$/);
      expect(enumKey(value)).toBe(key);
    }
    expect((root as Record<string, unknown>)[name]).toBe(values);
  });

  it.each(specEnums)("%s: schema.d.ts widens the union with (string & {})", (name, schema) => {
    const union = schema.enum.map((v) => JSON.stringify(v)).join(" | ");
    expect(schemaDts).toContain(`        ${name}: ${union} | (string & {});\n`);
    expect(schemaDts).not.toContain(`        ${name}: ${union};\n`);
  });
});

// One read per enum: the route it is served on, a body carrying the value, the
// SDK call, and where in the result the value lands.
interface Read {
  route: string;
  body: (v: string) => unknown;
  call: (c: FizzyClient) => Promise<unknown>;
  pick: (got: any) => unknown;
}

const user = (role: string) => ({
  id: "u1", name: "Jason Fried", role, active: true, email_address: "jason@example.com",
  created_at: "2025-12-05T19:36:35.401Z", url: "https://fizzy.do/999/users/u1",
});

const reads: Record<string, Read> = {
  CardStatus: {
    route: "*/999/cards/7",
    body: (status) => ({ id: "c1", number: 7, title: "Ship it", status, created_at: "2026-03-25T09:00:00.123+05:30", last_active_at: "2026-03-25T15:11:04Z" }),
    call: (c) => c.cards.get(7),
    pick: (got) => got.status,
  },
  UserRole: {
    route: "*/999/users/u1",
    body: user,
    call: (c) => c.users.get("u1"),
    pick: (got) => got.role,
  },
  BoardInvolvement: {
    route: "*/999/boards/42/accesses.json",
    body: (involvement) => ({ board_id: "42", all_access: false, users: [{ ...user("member"), has_access: true, involvement }] }),
    call: (c) => c.boards.listBoardAccesses("42"),
    pick: (got) => got.users[0].involvement,
  },
  ExportStatus: {
    route: "*/999/account/exports/e1",
    body: (status) => ({ id: "e1", status, created_at: "2026-02-01T12:00:00.000Z" }),
    call: (c) => c.miscellaneous.accountExport("e1"),
    pick: (got) => got.status,
  },
  WebhookDeliveryState: {
    route: "*/999/boards/42/webhooks/w1/deliveries.json",
    body: (state) => [{ id: "d1", state, created_at: "2026-02-01T12:00:00Z", updated_at: "2026-02-01T12:00:01Z" }],
    call: (c) => c.webhooks.listWebhookDeliveries("42", "w1"),
    pick: (got) => got[0].state,
  },
  AccessTokenPermission: {
    route: "*/my/access_tokens.json",
    body: (permission) => [{ id: "t1", description: "CI", permission, created_at: "2026-02-01T12:00:00Z" }],
    call: (c) => c.miscellaneous.listAccessTokens(),
    pick: (got) => got[0].permission,
  },
  BundleEmailFrequency: {
    route: "*/999/notifications/settings.json",
    body: (bundle_email_frequency) => ({ bundle_email_frequency }),
    call: (c) => c.miscellaneous.notificationSettings(),
    pick: (got) => got.bundle_email_frequency,
  },
};

const UNKNOWN = "zz_added_later";
const cases = specEnums.flatMap(([name, schema]) => [
  ...schema.enum.map((value) => [name, value, true] as const),
  [name, UNKNOWN, false] as const,
]);

describe("open enums on the wire", () => {
  it("has a read for every open enum", () => {
    expect(Object.keys(reads).sort()).toEqual(specEnums.map(([name]) => name).sort());
  });

  it.each(cases)("%s reads %s as sent and re-encodes it unchanged", async (name, value, known) => {
    const read = reads[name]!;
    const body = read.body(value);
    server.use(http.get(read.route, () => HttpResponse.json(body as any)));

    const got = await read.call(client());
    const picked = read.pick(got);
    expect(picked).toBe(value);
    expect(Object.values(constants[name]!).includes(picked as string)).toBe(known);
    // A list read returns a ListResult; its JSON is the array the server sent.
    expect(JSON.parse(JSON.stringify(got))).toEqual(body);
  });

  it.each([
    [enums.UserRole.Admin, "admin"],
    ["guest", "guest"],
  ])("sends role %s as the raw string", async (role, wire) => {
    let sent: Record<string, unknown> | undefined;
    server.use(
      http.patch("*/999/users/u1/role.json", async ({ request }) => {
        sent = (await request.json()) as Record<string, unknown>;
        return new HttpResponse(null, { status: 204 });
      }),
    );
    await client().miscellaneous.updateUserRole("u1", { role });
    expect(sent?.role).toBe(wire);
  });
});

describe("instants on the wire", () => {
  it.each([
    ["2026-03-25T09:00:00.123+05:30", "milliseconds and an offset"],
    ["2026-03-25T15:11:04Z", "no fraction and Z"],
    ["2026-03-25T15:11:04.123456Z", "microseconds"],
    ["2026-03-25T15:11:04-07:00", "no fraction and a negative offset"],
  ])("reads %s (%s) as the string the server sent, and re-encodes it unchanged", async (instant) => {
    const body = { id: "c1", number: 7, title: "t", status: "published", created_at: instant, last_active_at: instant };
    server.use(http.get("*/999/cards/7", () => HttpResponse.json(body)));
    const got = await client().cards.get(7);
    expect(got.created_at).toBe(instant);
    expect(got.last_active_at).toBe(instant);
    expect(JSON.parse(JSON.stringify(got))).toEqual(body);
  });

  it("does not parse an instant, so a malformed one reads as sent rather than failing the read", async () => {
    // The TypeScript SDK keeps instants as strings (no decode layer), so it
    // cannot reject a malformed one; the typed SDKs fail this read instead.
    const body = { id: "c1", number: 7, title: "t", status: "published", created_at: "yesterday", last_active_at: "2026-03-25T15:11:04Z" };
    server.use(http.get("*/999/cards/7", () => HttpResponse.json(body)));
    const got = await client().cards.get(7);
    expect(got.created_at).toBe("yesterday");
  });
});
