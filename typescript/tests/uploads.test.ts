import { describe, it, expect, beforeAll, afterAll, afterEach } from "vitest";
import { setupServer } from "msw/node";
import { http, HttpResponse } from "msw";
import { createFizzyClient } from "../src/index.js";

// What Rails' DirectUploadsController renders: the blob with its signed_id,
// ActionText's attachable_sgid, and the storage service's upload headers keyed
// by HTTP header name.
const DIRECT_UPLOAD = {
  "id": "blob-1",
  "key": "k1",
  "filename": "a.png",
  "content_type": "image/png",
  "byte_size": 3,
  "checksum": "rL0Y20zC+Fzt72VPzMSk2A==",
  "direct_upload": {
    "url": "https://storage.example.com/upload",
    "headers": {
      "Content-Type": "image/png",
      "Content-MD5": "rL0Y20zC+Fzt72VPzMSk2A==",
      "Content-Disposition": "inline; filename=\"a.png\"",
      "x-amz-meta-custom_key": "v1"
    }
  },
  "signed_id": "signed-123",
  "attachable_sgid": "sgid-456"
};

const BASE_URL = "http://localhost:9878";
const server = setupServer();
beforeAll(() => server.listen({ onUnhandledRequest: "error" }));
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

describe("UploadsService.createDirect", () => {
  it("sends the file under blob and keeps every upload header verbatim", async () => {
    let sent: unknown;
    server.use(
      http.post(`${BASE_URL}/999/rails/active_storage/direct_uploads`, async ({ request }) => {
        sent = await request.json();
        return HttpResponse.json(DIRECT_UPLOAD);
      }),
    );

    const client = createFizzyClient({ accessToken: "token", baseUrl: `${BASE_URL}/999`, enableRetry: false });
    const upload = await client.uploads.createDirect({
      blob: { filename: "a.png", content_type: "image/png", byte_size: 3, checksum: "rL0Y20zC+Fzt72VPzMSk2A==" },
    });

    expect(sent).toEqual({
      blob: { filename: "a.png", content_type: "image/png", byte_size: 3, checksum: "rL0Y20zC+Fzt72VPzMSk2A==" },
    });
    expect(upload.signed_id).toBe("signed-123");
    expect(upload.attachable_sgid).toBe("sgid-456");
    expect(upload.direct_upload.headers).toEqual(DIRECT_UPLOAD.direct_upload.headers);
  });

  it("surfaces a 422 as an error", async () => {
    server.use(
      http.post(`${BASE_URL}/999/rails/active_storage/direct_uploads`, () =>
        HttpResponse.json({ error: "Validation failed" }, { status: 422 }),
      ),
    );

    const client = createFizzyClient({ accessToken: "token", baseUrl: `${BASE_URL}/999`, enableRetry: false });
    await expect(
      client.uploads.createDirect({
        blob: { filename: "a.png", content_type: "image/png", byte_size: 3, checksum: "x" },
      }),
    ).rejects.toMatchObject({ httpStatus: 422 });
  });
});
