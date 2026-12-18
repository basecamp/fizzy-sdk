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
less compression and any TLS client certificate (a certificate configured there for your
own peers is never presented to the storage host; a `DialTLSContext` or `DialTLS` you
installed there still makes the handshake, so a certificate it presents is yours to scope), so a tighter bound you set there (its dial and TLS timeouts, a
`ResponseHeaderTimeout`) applies to the PUT too. A stall, or any of those bounds lapsing, is a retryable `CodeNetwork` error naming the phase (its cause a
`net.Error` with `Timeout()` true), resent like any network error; `WithTimeout` bounds
API requests, not this PUT. The URL is a credential until it expires (when is
the server's setting), so errors and logs name only its origin; a 403, 404 or 422 from storage carries a hint. A failed
upload leaves an unattached blob, which Active Storage purges on its own: start a new
upload.

## Operation catalog

Package `catalog` (`github.com/basecamp/fizzy-sdk/go/pkg/fizzy/catalog`) embeds every
operation the SDK generates, for tool gateways (an MCP server, a CLI's agent mode) that
list, describe and dispatch operations by name rather than call the typed services:

```go
cat, err := catalog.Load()
if err != nil {
	return err
}
op, _ := cat.Operation("DeleteCard")
// op.Method "DELETE", op.Path "/{accountId}/cards/{cardNumber}", op.Tag "Cards",
// op.IsDestructive() true, op.IsOpenWorld() false, op.HasUntrustedContent() false
```

Each `Operation` carries its operationId, tag, method, path template, description (where
the spec has one), `readonly`, `idempotent`, the effect traits, retry and pagination
policy, and its path, query and body JSON schemas with every `$ref` inlined. The effect
traits come from the spec, which declares them on every operation
(`spec/fizzy-traits.smithy`): `destructive` (it can remove a record, an attachment or
someone's access with no way back), `openWorld` (it opens a way out of the account: a
public link, a webhook or push destination, an email address) and `untrustedContent` (its response can carry text
someone other than the caller wrote). They are the MCP tool annotations' sources.

`catalog.json` is generated (`make catalog`, from `openapi.json` and
`behavior-model.json`) and checked byte for byte (`make catalog-check`); its shape is
basecamp-sdk's catalog's, plus `openWorld` and `untrustedContent`.
