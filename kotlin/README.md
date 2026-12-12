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

## Downloads

`uploads.download(url)` fetches a file behind an authenticated Fizzy URL, such as
a rich-text attachment's `url` or an export's `downloadUrl`, and returns a
`DownloadResult` whose `body` you read and close. A user's `avatarUrl` is not a
download URL: an uploaded avatar redirects twice, and hop 2 follows no redirect.

```kotlin
import com.basecamp.fizzy.download
import com.basecamp.fizzy.generated.uploads

account.uploads.download(attachment.url).use { result -> // "/123/rails/active_storage/blobs/redirect/…"
    File(result.filename).outputStream().use { out ->
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val n = result.body.read(buffer)
            if (n < 0) break
            out.write(buffer, 0, n)
        }
    }
}
```

`body.read` suspends until bytes come and returns -1 at the end; `readBytes()`
reads the rest whole and `copyTo(channel)` copies it to a `ByteWriteChannel`.
Closing the result (or the body) releases the connection, read or not.
`contentType` is `""` and `contentLength` -1 when the answer named none;
`filename` is the last segment of the URL's path, percent-decoded, or
`"download"`.

The URL is a path starting with a single `/` (resolved against the base URL)
or an absolute http(s) URL (moved to the base URL's origin, its fragment
dropped); anything else is a `FizzyException.Usage` before any request.

Hop 1 is a GET carrying the client's credential and User-Agent alone: no
`Accept`, no ETag store, and the call takes no `requestOptions`. It follows no
redirect, and a redirect to Fizzy's sign-in is a `FizzyException.Auth`. A
network error, 429, 502, 503 or 504 is resent under the client's retry settings
(after the answer's `Retry-After` in whole seconds, else the backoff); a 500 is
not, and its error is not retryable; with `enableRetry = false` it is sent once.
The client's `timeout` bounds each attempt until its answer's headers have come;
a 2xx's body is then the file, read for as long as it takes, so on the SDK's
stack the request and socket timeouts of the client's `HttpTimeout` (yours too,
on an `httpClient` you supplied) are lifted for that request. Hooks see hop 1's
URL as its origin alone. Under a `RequestExecutor` hop 1 is one `execute` of a
request carrying the User-Agent alone, whose `retryPolicy` retries 429, 502,
503 and 504, never 500; `DefaultExecutor` sends it as above, following no
redirect. An executor returns its answer read whole (`ExecutorResponse.body` is a
`ByteArray`), so a file it answers directly, having followed the redirect
itself, is held in memory and is not under the bounds below.

A redirect is followed only to an https URL (plain http only on localhost and
your `developmentHttpHosts`) carrying no username or password; anything else is
a `FizzyException.Api` with the redirect's status, rendering none of its
`Location`. Hop 2 fetches that signed URL with the User-Agent alone, on the
same client the upload PUT uses (the SDK's own, or your `storageEngine`), never
your `engine`, `httpClient` or executor, with no credential, even on the API's
own origin (the Disk service). It fires no hooks, is never resent, and follows
no redirect: a 3xx is "redirect N on the signed download hop is not followed",
and any other non-2xx is "download failed with status N", its body unread.

Hop 2 is bounded wherever no bytes move, never as a whole: 30 seconds to
connect (the storage client's connect timeout), then two minutes for the
storage service to answer, and, once it has, two minutes for each `read` to get
a byte. Ktor gives a GET without a body no signal that it has connected, so
there is no separate 40-second budget before the first byte as the upload
has: whatever the engine does after the connect (a proxy's `CONNECT`, the TLS
handshake) runs under the two-minute bound and is named as the wait for the
answer. The clock runs only while you are reading: time between your reads
isn't counted. A stall is a retryable `FizzyException.Network` naming the phase
("waiting for the storage service to answer", "reading the file from the
storage service") and the storage origin alone, thrown by `download` or by
`read`; every later `read` throws it again. Cancelling the coroutine that
reads cancels the read, and the body is then yours to close. No error, hook or
log line renders more of either URL than its origin. See the root README's
"Downloads" for the whole contract.
