# Fizzy SDK for Ruby

Installation, the client and the request options are in the repository's
[README](../README.md#ruby). This file covers what is Ruby's alone.

## Uploads

`uploads.upload` uploads a file in one call and answers a `Fizzy::UploadedFile`:

```ruby
file = client.uploads.upload(Pathname.new("diagram.png"), account_id: "12345")
client.cards.create(account_id: "12345", board_id: board_id, title: "Diagram",
  description: "<p>See #{file.rich_text_tag("The diagram")}</p>")
# A card's image takes file.signed_id, and so does a user's avatar:
# client.users.update(account_id: "12345", user_id: user_id, avatar: file.signed_id)
```

- **Sources.** A `Pathname` or `File` is streamed from disk, and its name is the default filename. A
  `String` holds the bytes and needs `filename:`. An IO that can seek, or a `Fizzy::RequestBody.stream`
  factory, is read from where it stands. A stream of unknown length needs `byte_size:`. An IO that cannot seek (a pipe, `$stdin`) is refused before any
  request, because the create needs the file's checksum first and the SDK never buffers a stream to take it.
  `content_type:` defaults to the extension's type, or `application/octet-stream` when the extension is
  unknown.
- **What it sends.** The SDK reads the file once to hash it (Content-MD5), then calls CreateDirectUpload with
  your `request_options:` and hooks. It then PUTs the bytes to the `direct_upload.url` the create answered,
  with exactly the headers the create answered and an exact Content-Length.
- **What the PUT leaves out.** The URL authenticates itself, so the PUT carries no Authorization, Cookie or
  request-option header, even when it is on the API's own origin. It goes through no app executor, fires no
  hooks, and follows no redirect: a 3xx is an `APIError` with its status. It runs on the SDK's own
  Net::HTTP, never on the adapter you gave `faraday:`. To send it through another transport, opt in with
  `Fizzy::Client.new(storage_faraday: ->(conn) { conn.adapter ... })`. That adapter is handed the bare PUT
  and the signed URL, and whatever it adds or follows is yours.
- **Resends.** A network failure or a 429, 502, 503 or 504 resends the PUT from the first byte with the same
  headers, under `Config#max_retries` and its backoff. `on_progress:` starts again from `(0, total)`
  on each resend.
- **Bounds.** The PUT is bounded wherever no bytes move, never as a whole, so a large file on a slow link
  still goes: 30 seconds to connect, 10 for each TLS handshake, and two minutes in which a proxy doesn't answer
  its `CONNECT`, the storage service takes no byte of the file, or it doesn't answer once the file is sent.
  These are Net::HTTP's per-wait timers, so each byte that moves restarts the clock, and time spent reading
  your source isn't counted. A lapse is a retryable `Fizzy::NetworkError` naming the phase ("timed out while
  sending the file"), resent like any network failure. Once storage's status has arrived, a body that stalls
  after it doesn't fail the upload: the status is the result. `Config#timeout` bounds API requests, not this
  PUT. `storage_faraday:` is called after these are set; an adapter it installs applies them as it does.
- **Changed sources.** The source is opened a second time before the create, and that opening feeds the
  first PUT. Every attempt reopens the source and sends at most the declared length, and a 2xx from storage
  is the upload's success. Storage checks the bytes against the Content-MD5 and length the create fixed, so
  a source changed since it was hashed, even at the same length, is refused there (a 422 or 400 with a hint)
  and not resent. A source that ends early or fails to read is a `UsageError`, also not resent.
- **The URL is a credential.** It can write the file until it expires (the server sets how long), so no
  error, log or hook names more than its origin.
- **Failures.** A 403, 404 or 422 from the storage service carries a hint. A failed PUT leaves the created
  blob unattached, and Active Storage purges it. Start a new upload.

## Executor conformance

`Fizzy::ExecutorConformance.run(executor)` is the shipped suite (the repository's
[README](../README.md#ruby) lists every case). Three of its cases are about redirects
and what an executor stores:

- `write-redirect-not-followed`: a PUT answered 302, a POST answered 307, and a client's
  board update answered 302 each reach the server once, and nothing is sent to the
  `Location`. The executor returns the 3xx, or raises the SDK's own `Fizzy::APIError`
  carrying it, as a wrapped `DefaultExecutor` does.
- `error-keeps-stored`: a board read under `CachePolicy::NETWORK_ONLY`, then answered 503
  and 500. A `CachePolicy::CACHE_ONLY` read that hit before the 5xx hits after it, with
  the bytes the server sent (a copy re-encoded from parsed JSON fails). One that missed
  must still miss.
- `redirected-read-whole`: the SDK's own board read, answered by a long-lived 302 with
  no body to a same-origin URL with a signed query, executed three times. Each answer is
  that 302 or the target's 200 with the target's body, and never the 302's empty body
  stored as a 200.

Each case has 60 seconds (`ExecutorConformance::DEFAULT_CASE_TIMEOUT`), retries
included. An executor that resends a 5xx read spends its backoff twice in
`error-keeps-stored`, and again on the 500 and 503 reads of `statuses-pass-through` and
`non-idempotent-once`. If your policy waits longer than about 25 seconds per failing read,
pass `case_timeout:` (seconds), or shorten the backoff for the conformance run (same
retry rule, shorter waits).
