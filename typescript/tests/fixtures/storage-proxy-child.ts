/**
 * uploads-stall.test.ts's proxy case, run in a child process because Node
 * reads HTTPS_PROXY (under NODE_USE_ENV_PROXY) once per process: uploads to
 * the https URL the API at argv[2] answers, through the proxy the parent set,
 * with the stall bound shortened to 500 ms, and prints the error it got as
 * one JSON line.
 */
import { createFizzyClient } from "../../src/client.js";
import { FizzyError } from "../../src/errors.js";
import { UploadsService } from "../../src/services/uploads-extensions.js";

const baseUrl = process.argv[2]!;
const client = createFizzyClient({ accessToken: "test-token", baseUrl, enableRetry: false });
const service = new UploadsService(client.raw, undefined, undefined, baseUrl, { stallTimeoutMs: 500 });
const started = Date.now();
try {
  await service.upload(new TextEncoder().encode("hello upload"), { filename: "logo.png" });
  console.log(JSON.stringify({ code: "none" }));
} catch (error) {
  const err = error as FizzyError;
  console.log(JSON.stringify({ code: err.code, retryable: err.retryable, message: err.message, elapsed: Date.now() - started }));
}
// The proxy's connection, never answered, would hold the process open.
process.exit(0);
