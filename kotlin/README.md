# Fizzy SDK for Kotlin

The root [README](../README.md) covers installation and the client. This page
covers what is particular to Kotlin.

## Uploads

`uploads.upload` uploads a file in one call and returns an `UploadedFile`: its
`signedId` sets a card's image, and `richTextTag()` (or `richTextTag(caption)`)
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
none of your `requestOptions`. It never goes through a `RequestExecutor`, fires
no hooks and follows no redirect. It runs on the client's Ktor engine with none
of your `HttpClient`'s plugins; under an executor, on the classpath's engine.
An OkHttp engine built with `preconfigured = yourOkHttpClient` still brings
that client's interceptors, cookie jar and redirect setting to the PUT, so give
the SDK an engine without them. The PUT is resent from the first byte on a
network error or 429, 502, 503 or 504 under the client's retry settings. Its URL
is a signed credential, good for five minutes from the create; no error renders
more of it than its origin. A failed PUT leaves an unattached blob, which Active
Storage purges: start a new upload.

For WorkManager or your own OkHttp call, `prepareUpload(path)` makes the create
and returns a `PreparedUpload` with the PUT unsent: send `method` to `url` with
exactly `headers` and the file as the body, on a client that adds no credential
and follows no redirect, then read the answer with
`decode(status, responseUrl)`. Or send it in process with
`sendPreparedUpload`. It is `@Serializable` for a worker's input, and it holds
the signed URL: store it as a credential (its `toString` names the origin
only), and after five minutes, or a relaunch past them, prepare a new one.
