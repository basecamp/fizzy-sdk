# Changelog

Rust-specific notes for the `fizzy-sdk` crate. Release notes for every language are on
the [GitHub releases](https://github.com/basecamp/fizzy-sdk/releases); this file carries
what a Rust consumer needs to know before upgrading.

## Unreleased

- **New:** read-your-writes tokens. The client keeps each `Fresh-After` token a write's
  response carries for 15 s and echoes the newest four on GETs, with `Cache-Control: no-cache`;
  `RequestOptions::freshness(FreshnessMode::Require)` fails a read the server didn't confirm
  `fresh` with `ErrorCode::NotConfirmed`, and `client.fresh_after()` exposes the jar
  (`tokens()`, `absorb`, `clear`). Against a server that sends no tokens nothing changes.
- **New:** idempotency keys. Every non-idempotent POST carries an `Idempotency-Key` (a quoted
  UUIDv7 the SDK mints, or the caller's own, sent as given). A create is resent only once the
  origin advertises `Idempotency-Key-Honored: ?1`; after a create's lost response while that is
  unknown, the client sends one `GetMyIdentity` probe. `Error::idempotency_key()` carries the
  key, and the server's refusals map to `ErrorCode::OutcomeUnknown`. Both `ErrorCode` variants
  are additions to a `#[non_exhaustive]` enum.
- **Behaviour change:** a keyed create's network error (or timeout) is no longer retryable,
  since a blind resend duplicates on a server that doesn't honour keys. MIGRATING.md has the
  details.

## 0.5.0

- **Breaking:** `RegisterDeviceRequestContent::token` and
  `CreatePushSubscriptionRequestContent::auth_key` are `SensitiveString` (were `String`): the
  push token and the push subscription's auth key are bearer members (basecamp-sdk SPEC §9
  "Bearer Members Render Redacted"), so `{:?}` prints them `[REDACTED]`. Build them with
  `.into()` from a `String` or `&str` (or `SensitiveString::new`) and read them with
  `expose()`; the wire form and equality are unchanged, and an empty value still prints `""`.
  The access and session tokens, the pending-authentication token, the magic-link code and a
  webhook's signing secret were already `SensitiveString` and are now marked bearer in the
  model itself rather than by the generator's own list.
- **Behaviour change:** a redirect answering a write (any method but GET or HEAD) is no longer
  followed, on any origin. A redirect off the Fizzy origin, or to a `Location` carrying
  userinfo, is still the `usage` refusal for every method; after those, a same-origin 3xx
  answering a PATCH, POST, PUT or DELETE comes back as the answer: the call fails with
  `api_error` carrying the 3xx's status and `X-Request-Id`, is not retried, and nothing is
  sent to the `Location`. Before, a 307 or 308 resent the write and its body there, and a 301,
  302 or 303 turned it into a GET whose 200 was taken as the write's success. A
  `DefaultExecutor` returns the 3xx as its response. GET and HEAD follow same-origin redirects
  as before. A `DefaultExecutor` handed a localhost URL off its base origin (a loopback test
  server) now follows a read's redirect within that URL's own origin, where before it refused
  it as off the Fizzy origin.
- `executor_conformance::run` checks three more cases: `write-redirect-not-followed`,
  `error-keeps-stored` (a stored copy survives a 503 and a 500 byte for byte) and
  `redirected-read-whole` (a read's long-lived 302 is never kept as an empty 200). An app
  executor that follows a write's redirect, stores a 5xx over a good copy, drops its copy on a
  5xx, re-encodes what it stores, or stores a redirect as an empty 200 now fails the suite.
- **Breaking:** `UpdateUserRequestContent::name` is `Option<String>` (was `String`), beside the
  new `avatar: Option<String>`, the signed id of an upload. An avatar-only update sends no name;
  Fizzy answers 422 to a blank one.

## 0.4.1

- The upload's storage PUT is no longer capped as a whole: the shipped storage client had
  `ClientBuilder::timeout` (30 s by default) as a whole-request timeout, so any upload that
  took longer failed. It is now bounded wherever no bytes move: 40 s to connect (TCP, TLS and a
  proxy's `CONNECT` share reqwest's one connect budget), and two minutes in which the transport
  takes no piece of the file or, once the last piece is handed over, the storage service
  doesn't answer. The stall bound is a watchdog in the upload itself, so it holds on a client
  named with `storage_http_client` too, whose own timeouts still apply. A stall is a retryable
  `network` error with `is_timeout()` true, its hint naming the phase ("connecting to the
  storage service", "sending the file", "waiting for the storage service to answer") and the
  storage's origin alone, and is resent under the client's retry settings. On Linux the shipped
  storage client raises reqwest's 30 s `TCP_USER_TIMEOUT` default to two minutes. The bounds
  are constants; `ClientBuilder::timeout` bounds API requests only.

## 0.4.0

- **Breaking:** `boards().update(id, body)` returns `Option<Board>` (was `Board`): Fizzy answers
  204 with no body when the update removes the caller's own access to the board, and that is
  `Ok(None)` rather than a decode error. A 200 is `Some(board)`. The generator makes any
  operation carrying `x-fizzy-no-content-success` optional this way, through the new
  `Client::send_optional`.
- `ClientBuilder::development_http_hosts`: hosts that may use plain `http` as localhost may,
  for a Fizzy on the LAN or a self-hosted development box (`http://fizzy.10.0.1.1.nip.io:3006`).
  Code only and empty by default; exact, case-insensitive host match at any port, no wildcards;
  a malformed entry fails `build` with `usage`. An HTTPS exemption only: absolute URLs,
  redirects, pagination `Link`s and the default executor's credential check still hold a
  listed host to the base URL's origin. `MagicLinkFlow::from_builder` and
  `resume_from_builder` carry it. `security::require_secure_endpoint` stays on the localhost
  rule.
- **Breaking:** card numbers are 64-bit: every `card_number` parameter, `Card::number`,
  `NotificationCard::number` and `ActivityEventable::number` are `i64` (were `i32`), and so is
  `AccountSettings::cards_count`. A number past
  `i32::MAX` now reaches the URL and decodes intact.
- **Breaking:** `boards().publish(id)` returns the published `Board` (was `()`): Fizzy answers
  201 with it, carrying its `public_url`.
- **Breaking:** `webhooks().list(board_id)` answers a `Page<Vec<Webhook>>` (was `Vec<Webhook>`),
  since Fizzy pages the list; walk it as any `Page`, or read one with the new
  `webhooks().list_page(board_id, continuation)`.
- **Breaking:** the raw verbs' retry knobs, `RequestOptions { no_retry, idempotent }`, are
  renamed `RetryOptions` (same fields, same `new()`/`no_retry()`/`idempotent()`), and
  `get_with`/`post_with`/`put_with`/`patch_with`/`delete_with` take `&RetryOptions`.
  The name `RequestOptions` now means per-call request options (below).
- Per-call request options: `RequestOptions` (caller headers, opaque values, a `configure`
  hook), carried by `AccountClient::with_request_options`, `Client::with_request_options` and
  `MagicLinkFlow::with_request_options` on every request a call makes, including retries,
  same-origin redirect hops and every page of a walk. A page keeps the options of the read
  that fetched it (`Page::request_options`). Owned headers (`Authorization`, `Cookie`,
  `User-Agent`, `Accept`, `Content-Type`), transport headers and unsendable names or values
  are refused as `usage` before anything is sent, as is a `configure` that moves the origin or
  method. `HttpClient` gains `send_with_options`, which defaults to `send`. A call with a caller
  header or `configure` bypasses the `ETag` cache.
- A request executor: `ClientBuilder::executor` sends every API request through an app's own
  `RequestExecutor` once, with no credentials, retries, redirects or cache of the SDK's, and maps
  the answer as the SDK maps its own. `Client::default_executor()` hands out the SDK's stack as a
  `DefaultExecutor` to wrap. New types: `ExecutorRequest`, `ExecutorResponse`, `ExecutorError`,
  `RequestBody` (bytes, file or stream, with progress). `Client::supports_upload_progress` says
  whether progress is reported. `http_client` or `cache` beside an executor is refused at `build`,
  and a request options `configure` hook is refused under one. The `executor-conformance` feature
  adds `executor_conformance::run`, the suite an executor is checked against. A call dropped while
  its executor is running (a `tokio::time::timeout` or `select!`) still fires `on_request_end`,
  with a cancelled error, so every request start has its end.
- **Breaking:** an app executor's own error (`ExecutorError::Other`) comes back as a
  non-retryable `network` error; `Error::executor_error()` returns it as the app raised it.
- `build` refuses `Config::cache_enabled` beside an executor.
- `ExecutorRequest::skip_auth`: send without the client's auth strategy. `MagicLinkFlow` sets
  it on `CreateSession` and the redeem, so under an executor that wraps a signed-in
  `DefaultExecutor` the flow no longer carries that client's session cookie or bearer token:
  creating a session sends no credential, and the redeem sends exactly the pending cookie,
  resumed or not. The default executor honours it on every attempt and redirect hop; an app
  executor that authenticates should honour it too. `false` for every generated operation.
- `MagicLinkFlow::resume_from_builder`: resumes a sign-in from a persisted pending token over a
  builder of the caller's own, so a redeem after a restart goes through its request executor with
  the pending cookie, as `from_builder` does for a flow started in-process.
- The default executor applies the request's own headers after auth, on every attempt and
  same-origin redirect hop.
- A 504 is `cache_miss` when the final hop's request carried `only-if-cached`.
- `ErrorCode::CacheMiss` (`cache_miss`, exit 11, `EXIT_CACHE_MISS`): a cache-only read
  (`Cache-Control: only-if-cached`) that nothing stored could answer. The SDK's own stack sends
  such a request once, and its 504 is `cache_miss` with the status kept and not retryable.
  `ErrorCode` is `#[non_exhaustive]`, so a match with a `_` arm keeps compiling.
- `ExecutorResponse::not_modified` (`with_not_modified()`): an app executor whose cache
  revalidated a stored response and was answered 304 marks the stored 200 it returns, and the
  hooks report it as `RequestResult::from_cache`. Read only on a GET answered 2xx. The
  `DefaultExecutor` sets it when its `ETag` cache answered the origin's 304, never for a
  cache-only read or a redirected 304. The conformance suite gains a `not-modified` case.
- `Error::is_timeout()` tells a transport timeout from other network errors, and
  `Error::executor_error()` returns an app executor's own error. `HttpClient` gains
  `send_stream`, defaulting to reading the body whole and calling `send`. The shipped
  `ReqwestClient` streams it, and reqwest's `stream` feature is now on.
- A field is an instant (`DateTime`) when `openapi.json` says `format: date-time`,
  not because its name ends in `_at`. Every field that was `DateTime` still is, the
  request bodies' `created_at`/`last_active_at` included: the spec now marks those
  `format: date-time` too.
- **Breaking:** the seven value sets Fizzy declares are open enums, not `String`:
  `CardStatus` (`Card::status`, `NotificationCard::status`, `ActivityEventable::status`),
  `UserRole` (`User::role`, `BoardAccessUser::role`), `BoardInvolvement`
  (`BoardAccessUser::involvement`), `ExportStatus` (`AccountExport::status`,
  `DataExport::status`), `WebhookDeliveryState` (`WebhookDelivery::state`),
  `AccessTokenPermission` (`AccessToken::permission`) and `BundleEmailFrequency`
  (`NotificationSettings::bundle_email_frequency`). Each is `#[non_exhaustive]`, with a
  variant per declared value and `Unknown(String)` for a value Fizzy adds later, which
  keeps its exact string and serializes back unchanged. Match on the variants (with a
  `_` arm), or read `.as_str()` where you compared strings; `is_known()` tells the two
  apart, `From<&str>`/`From<String>` build one, `Display` prints the wire value, and
  `Default` is `Unknown("")`. Request fields that take these values (`role`,
  `permission`, `involvement`, `bundle_email_frequency`) stay `String`.
- Single-page reads: each of the thirteen `Link`-paginated list methods has a `_page`
  sibling (`boards().list_page(continuation)`) that sends one request, and
  `Page::next()` answers the continuation for the page after it. `X-Total-Count` now
  reads only as a plain non-negative decimal integer (`+42` reads as no count).
- Page siblings refuse, with a usage error before any request, a continuation whose path
  is not the one their account and path parameters build. `search().search_page` takes
  `q: Option<&str>`: required for the first page, ignored with a continuation.
- A `Link` sent as several header fields is read as one, so a `rel="next"` in any of
  them is found.
- **Breaking:** `cache::CachedResponse` has two new public fields, `link` and
  `total_count` (`Option<String>`), the headers a 304 is answered with so a cached page
  keeps its next page. A struct literal naming only `etag` and `body` no longer compiles:
  build one with `CachedResponse::new(etag, body)` (headers `None`) or add
  `..Default::default()`. A custom `ResponseCache` that stores entries should keep both
  fields; one that drops them still works, but a 304 then reads as a last page.
- `ResponseCache` has a provided method, `set_if_unchanged(key, expected, response)`: a
  304 stores its merged `ETag`, `Link` and `X-Total-Count` through it, only while the
  key still holds the entry the request revalidated, so a newer response stored meanwhile
  is not rolled back. `InMemoryCache` and `FileCache` check and write under their lock.
  The default stores nothing; a custom cache that keeps it still answers every 304 from
  the entry revalidated, but a later 304 restores the first 200's headers rather than the
  latest. Override it to keep them.
- **Breaking:** dates and times are [jiff](https://docs.rs/jiff/1)'s, not chrono's.
  chrono is unmaintained ([RUSTSEC-2026-0543](https://rustsec.org/advisories/RUSTSEC-2026-0543)),
  and basecamp-sdk made the same move. `fizzy_sdk::DateTime` is `jiff::Timestamp`
  (was `chrono::DateTime<Utc>`), and `fizzy_sdk::jiff` re-exports the crate. Every
  generated instant field changes type with it.
- Reading is unchanged for the timestamps Fizzy sends: RFC 3339 with any offset reads to
  the same instant. Writing is in UTC with `Z` as before, but at the shortest precision
  that keeps the value, so `.100Z` is now written `.1Z`. `Display` prints RFC 3339
  (`2026-01-01T00:00:00Z`) rather than `2026-01-01 00:00:00 UTC`. A leap second reads
  as `:59`, and shapes Fizzy does not send read differently at the edges: more than nine
  fractional digits and trailing whitespace are refused, `+05` and `[zone]` suffixes are
  accepted.
- `Retry-After` dates still parse as RFC 2822, a leap second still names the second
  after it, and a comment glued to the zone (`GMT(x)`) is no longer read.

## 0.3.0

First release of `fizzy-sdk` on crates.io. The crate is generated from the same Smithy
model as the other five SDKs and runs the shared conformance fixtures.

- Bearer and cookie authentication, and the magic-link login flow.
- Every operation in the model, generated into `services` with a public route table.
- Per-operation retry policy from the behavior model, `Retry-After` honored.
- `Link` pagination with same-origin enforcement, `Page<T>` and item streams.
- Structured `Error` with codes, hints, HTTP status and request id.
- Hooks, `tracing` spans, ETag caching, circuit breaker, bulkhead and rate limiter.
- Webhook signature verification.
- MSRV 1.88; `rustls` only.
