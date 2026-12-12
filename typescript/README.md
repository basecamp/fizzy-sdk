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

## Downloads

`client.uploads.download(url, { signal }?)` downloads a file Fizzy serves behind an
authenticated URL in one call: a rich-text attachment's `url`, an export's
`download_url`, or any other blob URL on the API. It resolves a `DownloadResult`:

```ts
import { createWriteStream } from "node:fs";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";

const file = await client.uploads.download(attachment.url);
// file.contentType, file.contentLength (-1 when unknown), file.filename
await pipeline(Readable.fromWeb(file.body), createWriteStream(file.filename));
```

`body` is a `ReadableStream<Uint8Array>`: read it to its end or `cancel()` it, which
lets the connection go. `contentType` is the answer's Content-Type, or `""` when it
sent none. `contentLength` is its Content-Length, or -1 when it sent none or the body
is content-encoded (the stream yields the decoded bytes, so the header's length is
not theirs). `filename` is the URL's last path segment, percent-decoded, or
`download`.

The URL is a path beginning with a single `/` (a rich-text attachment's `url`,
which names its account), resolved against the base URL, or an absolute `http` or
`https` URL, whose origin is replaced by the base URL's, keeping its path and query.
Anything else (`//host/x`, a relative path, another scheme, a backslash or control
character) is `usage` before any request. A user's `avatar_url` is not a download
URL: an uploaded avatar redirects to a resized variant, which redirects again, and
hop 2 follows no redirect.

Hop 1 is the API: one `GET` with the client's credentials and the SDK's User-Agent
alone (no JSON headers, no cache directive, no ETag cache), following no redirect.
It is resent on a network error and on 429, 502, 503 and 504 under the client's
`enableRetry`, honouring `Retry-After`; a 500 is never resent and isn't
retryable. Under a request executor it is one `execute`, whose retry policy leaves
out 500; an executor that followed the redirect itself has fetched the file.
`defaultExecutor` sends no downloads: under it, or a wrapper that hands it the
request, `download` rejects as `usage` before any request.
`requestTimeoutMs` bounds hop 1 until its headers have come, not the body of a 2xx.
The request hooks see it at its origin alone. A redirect to Fizzy's sign-in
(`/session` or `/session/…` on the API's origin) is `auth_required`. A
`Location` that is missing, doesn't parse, carries a username or password, or isn't
`https` (plain `http` only to a host the base URL may use plainly, `localhost`)
is an `api_error` on the 3xx status that renders none of it. A 2xx is the file
itself; any other status is mapped as for any request.

Hop 2 is the storage service: one `GET` to the redirect's target (presigned S3 on
Fizzy SaaS, the Disk service on the API's own origin when self-hosted) on the
platform `fetch`, never the client's `fetch` option or executor, with the
User-Agent alone: no credential, no cookie, no hooks. It is never resent and follows
no redirect ("redirect N on the signed download hop is not followed"). A non-2xx is
"download failed with status N", an `api_error` whose body isn't read.

Hop 2 is bounded wherever no bytes move, never as a whole, so a large file on a slow
link still comes: undici's 10 seconds to connect (the TLS handshake included), and
two minutes for the request to go, for the storage service to answer, or, once it
has, for a read of the body to get a byte. Time you spend between reads isn't
counted. A stall is a retryable `network` error naming the phase, from the call or
from a read of `body`; it isn't resent. Those phases are timed at Node's transport
where the global `fetch` is Node's own; where you've replaced it (an interceptor
such as MSW, an npm undici's), or under Bun or Deno, connecting can't be told from
waiting, so the whole wait is timed as the answer's and the connect bound is your
fetch's. Cancel the call, or a read in progress, with `signal`: it rejects with the
signal's reason.

The redirect's target is a credential: no error, hook or log line renders it past
its origin, and no error renders hop 1's path or query either.

Downloads need a server runtime (Node, Bun or Deno). A browser's `fetch` hides a
redirect's `Location` (`redirect: "manual"` yields an opaque answer), so there
`download` fails with an explicit `usage` error rather than following it with the
browser's cookies.
