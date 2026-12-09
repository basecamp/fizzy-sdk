/**
 * uploads-stall.test.ts's fresh-process case: in a process that has not yet
 * called fetch or touched any of its interfaces, as one whose API calls go
 * through an app's own transport, storageRoute() still finds undici's global
 * dispatcher. Prints whether it did, as one JSON line.
 */
import { storageRoute } from "../../src/services/storage-stall.js";

console.log(JSON.stringify({ found: storageRoute(globalThis.fetch)?.dispatcher !== undefined }));
