# Fizzy SDK for Kotlin

The root [README](../README.md) covers installation and the client. This page
covers what is particular to Kotlin.

## Uploads

`uploads.upload` uploads a file in one call and returns an `UploadedFile`: its
`signedId` sets a card's image or a user's avatar (`UpdateUserBody(avatar = …)`), and `richTextTag()` (or `richTextTag(caption)`)
is the `<action-text-attachment>` tag to put in a description or comment body.

```kotlin
import com.basecamp.fizzy.generated.uploads
import com.basecamp.fizzy.upload
import com.basecamp.fizzy.uploadFile

val account = client.forAccount(accountId)
val photo = account.uploads.uploadFile("/path/to/photo.jpg")
val chart = account.uploads.upload(pngBytes, "chart.png", onProgress = { sent, total -> println("$sent/$total") })
val body = "See ${chart.richTextTag(caption = "Q3")}"
```

The source is a `ByteArray`, a file path (read as it is sent, never held whole),
or a `RequestBody` of known length; a stream's `open` must return a fresh
channel over the same bytes each time it is called. A one-shot stream is refused
before any request: the SDK reads the source once for its `Content-MD5`, opens it
once more to check it can, and again for each send. The content type defaults
by the filename's extension, else `application/octet-stream`.

The call hashes the file, creates a direct upload (the generated
`createDirect`, with your `requestOptions` and hooks), then PUTs the bytes to
the `direct_upload.url` the create answered. That PUT carries no credential,
even when the URL is on the API's own origin: no `Authorization`, no cookie,
none of your `requestOptions`. It never goes through your `engine`,
`httpClient` or `RequestExecutor`, fires no hooks and follows no redirect: it
runs on a client of the SDK's own over the classpath's Ktor engine, so an
OkHttp client's interceptors and cookie jar never see it. To run it on an
engine of your own, opt in with `FizzyClient { storageEngine = ... }`; that
engine must add no credential and follow no redirect itself. The PUT is resent
from the first byte on a network error or 429, 502, 503 or 504 under the
client's retry settings, and every attempt sends exactly the number of bytes
hashed before the create. It is bounded wherever no bytes move, never as a
whole, so a large file on a slow link still goes: 30 seconds to connect, 40 for
everything before the first byte of the file is taken (the connect, a proxy's
`CONNECT` and the TLS handshake together, which Ktor doesn't time apart), and
two minutes in which the engine takes no byte of the file or the storage
service doesn't answer once it is sent. A stall, or the connect timing out, is
a retryable `FizzyException.Network` naming the phase, resent like any network
error. An engine that takes the body before it has connected (Ktor's Apache5
does, for a body small enough to fit its buffers) ends that 40-second window
early: its proxy `CONNECT` and TLS handshake then run under the two-minute
bound, and a stall there is named as the wait for the answer; the client's `timeout` bounds API requests, not this PUT. Time spent
reading your source or in `onProgress` doesn't count, and once the answer's
status has come it stands. The SDK sees progress where the engine takes the
file, ahead of buffers holding megabytes (more over TLS), so a transfer slow
enough that one of those takes two minutes to drain can read as stalled. The storage service checks them against the
Content-Length and Content-MD5 the create signed, so a file changed since its
hash is refused there (a 422 from Disk, with a hint; a 400 from S3), not stored
as other bytes. A
source that ends early or cannot be read fails as a usage error, and is not
resent. Its URL is a
signed credential until it expires; no error renders more of it than its
origin. A failed PUT leaves an unattached blob, which Active Storage purges:
start a new upload.

For WorkManager or your own OkHttp call, `prepareUpload(path)` makes the create
and returns a `PreparedUpload` with the PUT unsent: send `method` to `url` with
exactly `headers` and the file as the body, on a client that adds no credential
and follows no redirect, then read the answer with
`decode(status, responseUrl)`. Or send it in process with
`sendPreparedUpload`. It is `@Serializable` for a worker's input, and it holds
the signed URL: store it as a credential (its `toString` names the origin
only), and once the storage service refuses it as expired, prepare a new one.
Its `signedId` names the blob before any byte is sent: keep the file unchanged
until its PUT has answered, and once a PUT has answered 2xx, never send that
prepared upload again.
