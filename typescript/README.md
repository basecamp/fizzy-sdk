# @37signals/fizzy

TypeScript SDK for the Fizzy API. The repository's [README](../README.md) covers
installation, the client, request options and the executor; this file covers
what is particular to TypeScript.

## Uploads

`client.uploads.upload` uploads a file in one call and returns an `UploadedFile`:
its `signedId` sets a card's image or a user's avatar (`users.update(id, { avatar })`), and `richTextTag(caption?)` renders the
`<action-text-attachment>` that embeds it in a description or comment.

```ts
import { openAsBlob } from "node:fs";

const file = await client.uploads.upload(await openAsBlob("logo.png"), { filename: "logo.png" });
await client.comments.create(cardNumber, { body: file.richTextTag("The new logo") });
```

The source is a `Uint8Array`, an `ArrayBuffer`, a `Blob` or `File` (a `File` names
itself), or `{ stream: () => ReadableStream, size }`. The file is read twice: hashed
first (Active Storage takes its MD5 at create), then sent. So a stream is a
function that opens a fresh one each time. It is opened twice before the create
(once to hash, and once kept for the first PUT), so a bare `ReadableStream`, or a
function that can open only once, is refused before any blob is made. Bytes are copied at the call. Each PUT sends exactly the hashed size: a stream that
ends short fails as `usage` and is never resent, and one that runs longer is cut at
that size. The storage service checks the bytes it receives against the checksum the
create took, so a stream that yields other bytes than it did when hashed is refused
there (its status's error, with the 422 hint on Disk), never saved.

`options` takes `filename` (required unless the source is a `File`),
`contentType` (defaults to the `Blob`'s type, then the extension's, then
`application/octet-stream`) and `onProgress(bytesSent, totalBytes)`. A stream
reports each chunk; bytes and a `Blob` report on completion; a resend starts again from 0.

The bytes go by PUT to the `direct_upload.url` the create answered: S3's presigned
URL on Fizzy SaaS, the Disk service's on the API's own origin when self-hosted.
That PUT is not an API request. It goes on the platform `fetch`, never the client's
`fetch` option or executor, with no credential, no cookie and none of the
call's request-option headers (only its `signal`), follows no redirect, and fires
no request hooks. It carries exactly the headers the create answered plus
Content-Length and, outside a browser, the SDK's User-Agent (in a browser it would
need the bucket's CORS rules to allow it). A network error or a 429, 502, 503 or 504 resends it
from the first byte under the client's `enableRetry`. On Node it is bounded wherever no
bytes move, never as a whole, so a large file on a slow link still goes: undici's 10
seconds to connect (the TLS handshake included), and two minutes in which the transport
takes no byte of the file, a proxy doesn't answer its `CONNECT`, or the storage service
doesn't answer once the file is sent. Time spent reading your source doesn't count. A
stall, or the connect bound lapsing, is a retryable `network` error naming the phase (its
`cause` a `TimeoutError`, never an `AbortError`: you cancelled nothing), resent like any
network error; `requestTimeoutMs` bounds API requests, not this PUT. The answer's status
is the result; its body isn't read. Those bounds are timed at Node's transport where
the global `fetch` is Node's own. Where you've replaced it (your own `fetch`, an npm
undici's, an interceptor such as MSW), the SDK calls yours with no dispatcher of its
own and times the reads of the body it hands over instead, which run a chunk or two
ahead of the socket; the connect bound is then your fetch's. Under an undici
`MockAgent` in the dispatcher slot Node's fetch reads, whichever `fetch` reaches it, the PUT
goes unwatched, so the mock's body matchers see the bytes. In a
browser, Bun or Deno the PUT runs on the platform's own bounds only. Cancel it with the
call's `signal`.

The URL is `https`, or plain `http` only to a host the base URL may use plainly
(`localhost`); anything else is `usage` before the PUT. The URL is a credential that
expires after a lifetime the server sets: no error renders more of it than its
origin, and none carries the create's body or the caller's stream error. A refused PUT keeps
its status's usual error code, with a hint for 403, 404 and 422. When the PUT fails,
the blob the create made is left for Active Storage to purge; start a new upload.

In a browser the platform frames the body: a `Blob` or bytes go with their length,
but a stream body can't carry a Content-Length, which the storage service requires,
so a stream source is refused as `usage` before any request: pass a `Blob`, a
`File` or the bytes there.
