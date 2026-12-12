/**
 * UpdateUser carries the avatar as the signed id of an upload, and a body with
 * only one of name and avatar sends only that key: a blank name is a 422.
 * (Go's users_avatar_test.go.)
 */
import { describe, it, expect, beforeAll, afterAll, afterEach } from "vitest";
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";
import { createFizzyClient } from "../src/index.js";

const BASE_URL = "http://localhost:9879";
const USER = {
  id: "u1",
  name: "Kevin",
  role: "member",
  active: true,
  email_address: "k@example.com",
  created_at: "2026-01-01T00:00:00Z",
  url: "https://fizzy.example/999/users/u1",
  avatar_url: "https://fizzy.example/999/users/u1/avatar",
};

const server = setupServer();
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

describe("UsersService.update", () => {
  for (const [name, body, want] of [
    ["avatar alone", { avatar: "signed-123" }, '{"avatar":"signed-123"}'],
    ["name alone", { name: "Kevin" }, '{"name":"Kevin"}'],
    ["both", { name: "Kevin", avatar: "signed-123" }, '{"name":"Kevin","avatar":"signed-123"}'],
  ] as const) {
    it(`sends only the fields given: ${name}`, async () => {
      let sent: string | undefined;
      server.use(
        http.patch(`${BASE_URL}/999/users/u1`, async ({ request }) => {
          sent = await request.text();
          return HttpResponse.json(USER);
        }),
      );
      const client = createFizzyClient({ accessToken: "token", baseUrl: `${BASE_URL}/999`, enableRetry: false });
      const user = await client.users.update("u1", body);
      expect(user.id).toBe("u1");
      // The exact bytes: no name key beside an avatar alone, no avatar key beside a name alone.
      expect(sent).toBe(want);
    });
  }
});
