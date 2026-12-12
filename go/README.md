# Fizzy Go SDK

The repository's [README](../README.md) covers the client, request options and the
request executor. This file covers what is Go's alone.

## Uploads

`UploadsService.Upload` stores a file in one call and returns an `UploadedFile`:

```go
file, err := fizzy.FileBody("", "/path/to/logo.png")
if err != nil {
	return err
}
uploaded, err := account.Uploads().Upload(ctx, file, nil)
if err != nil {
	return err
}
description := "<p>Our logo</p>" + uploaded.RichTextTag("The logo") // embeds AttachableSGID
// uploaded.SignedID sets a card's image, or a user's avatar:
// account.Users().Update(ctx, userID, &generated.UpdateUserRequest{Avatar: uploaded.SignedID})
```

The source is a `RequestBody`: `FileBody`, `BytesBody` (give `UploadOptions.Filename`), or
`StreamBody` with its exact length and an `Open` that yields the same bytes each time it
is called. A stream of unknown length, or one that can't be opened a second time, is
refused before anything is sent. Each PUT attempt sends exactly the length measured
before the create: a source that has grown is cut there, and one that ends early or fails
to read is a usage error, never resent. A source edited at the same length is refused by
storage, which checks the MD5 the create named (the 422 carries a hint); a 2xx from
storage is success. Keep the bytes the same until `Upload` returns. The content
type defaults to the one the filename's extension names, else
`application/octet-stream`; `UploadOptions.OnProgress` reports the bytes sent.

`Upload` reads the source once to take its MD5, which Active Storage requires, then
creates the direct upload (`CreateDirectUpload`, with ctx's request options and the
client's hooks), then PUTs the bytes to the `direct_upload.url` it answered: S3 on Fizzy
SaaS, the Disk service on the API's own origin when self-hosted. That PUT carries no
credential of the client's, none of ctx's request-option headers, and no hook fires for
it; it never goes through `WithTransport`, `WithHTTPClient` or an executor, and follows
no redirect. It is resent from the first byte on a network error or a 429, 502, 503 or
504, under the client's retry settings. It is bounded wherever no bytes move, never as a
whole, so a large file on a slow link still goes: 40 seconds to have a connection (dial,
TLS handshake and a proxy's `CONNECT` as one budget, under whatever dialer your process
installed on `http.DefaultTransport`), and two minutes in which no byte of the file is
taken, the storage service doesn't answer once the file is sent, or its answer delivers no
byte. The storage transport is a clone of `http.DefaultTransport` as your process has it,
less compression, so a tighter bound you set there (its dial and TLS timeouts, a
`ResponseHeaderTimeout`) applies to the PUT too. A stall, or any of those bounds lapsing, is a retryable `CodeNetwork` error naming the phase (its cause a
`net.Error` with `Timeout()` true), resent like any network error; `WithTimeout` bounds
API requests, not this PUT. The URL is a credential until it expires (when is
the server's setting), so errors and logs name only its origin; a 403, 404 or 422 from storage carries a hint. A failed
upload leaves an unattached blob, which Active Storage purges on its own: start a new
upload.

## Downloads

`UploadsService.Download` fetches a file behind an authenticated Fizzy URL, such as a
rich-text attachment's `url` or an export's `download_url`, and returns a
`DownloadResult` whose `Body` you read and close:

```go
result, err := account.Uploads().Download(ctx, attachment.URL) // "/123/rails/active_storage/blobs/redirect/…"
if err != nil {
	return err
}
defer result.Body.Close()
out, err := os.Create(filepath.Join(downloadsDir, result.Filename)) // Filename names no directory
if err != nil {
	return err
}
defer out.Close()
_, err = io.Copy(out, result.Body)
```

The URL is a path (resolved against the base URL) or an absolute URL (moved to the base
URL's origin). Hop 1 is an authenticated GET through the client's transport, hooks and
executor, following no redirect; a redirect to Fizzy's sign-in is a `CodeAuth` error.
`DefaultExecutor` sends no downloads: under it, or a wrapper that hands it the request,
`Download` is a `CodeUsage` error before any request.
Hop 2 fetches the redirect's signed target over the same transport `Upload`'s PUT uses,
never `WithTransport`'s, `WithHTTPClient`'s or an executor's, with no credential, and is
never resent by the SDK (net/http itself replays a GET once when a pooled connection
closes before any answer). It is bounded wherever no bytes move: 40 seconds to connect, and two
minutes for the storage service to answer or for a `Read` of `Body` to get a byte. Time
between your reads isn't counted, and a stall surfaces from `Download` or from `Read` as
a retryable `CodeNetwork` error. `ContentLength` is -1 when the storage service named
none. See the root README's "Downloads" for the whole contract.

