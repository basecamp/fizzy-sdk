# Migrating

Upgrade notes for consumers of the Fizzy SDKs. One section per release that
breaks something, newest first. Read the section for your version range before
you upgrade, not after.

---

# Unreleased

## Every SDK: idempotency keys on creates, and read-your-writes tokens

You don't need to change any code, and no signature changed. Against today's Fizzy
server, two things differ on the wire:

- **A key on every create.** Every POST that isn't already safe to resend (a create, a
  move, a triage, a publish) carries `Idempotency-Key: "<uuidv7>"`. Today's server
  ignores it. A key you pass as a caller header is sent as given, as before. A caller
  key that no header can carry (empty, over 257 characters, or holding a character
  outside `0x20`–`0x7E`) is now a `usage` error before anything is sent.
- **One probe after a lost create.** Suppose a client hasn't yet had a 2xx, and a create
  then fails with its response lost (a network error or timeout once it may have been
  sent). The client sends one `GetMyIdentity` to ask whether the server honours keys.
  Today the answer is no, and the create's error surfaces as it always did.

No create is resent, nothing is read differently, and every error keeps its type and
code, except in TypeScript: a create's lost response, or the client's own request
timeout, was the fetch's own `TypeError` or `AbortError` and is now a `FizzyError` with
code `network` (a caller's own abort still passes through as its `AbortError`). Two
things change on a create's errors:
- Each error carries the key the create sent, except in Swift, whose closed `FizzyError`
  can't gain one: pass your own key there.
- A create's network error is no longer marked retryable, except in Swift, whose
  `FizzyError.network` derives it from the case. A blind resend of a create duplicates
  it on a server that doesn't honour keys.

If your code resent a create because its network error said retryable, resend it under
the key that error carries, or not at all.

| SDK | A create's lost response | The key on it |
|-----|--------------------------|---------------|
| Go | `*fizzy.Error`, code `network`, `Retryable` false (was true) | `Error.IdempotencyKey` |
| TypeScript | `FizzyError`, code `network`, `retryable` false (was the fetch's own error: a `TypeError`, or an `AbortError` at the request timeout) | `idempotencyKey` |
| Ruby | `Fizzy::NetworkError`, `retryable?` false (was true) | `idempotency_key` |
| Kotlin | `FizzyException.Network`, `retryable` false (was true) | `idempotencyKey` |
| Rust | `Error` with `ErrorCode::Network`, `is_retryable()` false (was true) | `Error::idempotency_key()` |
| Swift | `FizzyError.network`, unchanged, still `isRetryable` | none: pass your own key |

**Creates declare a retry block.** In `openapi.json` and `behavior-model.json`, every
create but the four session operations now declares `maxAttempts: 3` on `[429, 503]`,
where it declared `maxAttempts: 1`. This changes nothing today: a create is still sent
once in every SDK. A tool that reads the spec's retry metadata and resends a POST on it
should read the operation's idempotency, not the block. TypeScript's own middleware used
to read only the block. It now gives a POST that isn't idempotent one attempt, whatever
the block says, as the other SDKs already did.

**Go only.** `net/http` treats a request carrying `Idempotency-Key` as safe to resend on
a dropped keep-alive connection. While the server hasn't said it honours keys, the Go
client takes that resend away from a create. It does so by dropping the request's
`GetBody`, which costs two other resends:
- The replay of a create's body on a 307 or 308. The client never followed a write's
  redirect anyway (v0.5.0).
- HTTP/2's own resend of a create whose stream the server refused unprocessed (a GOAWAY
  at a deploy, or a REFUSED_STREAM). Such a create now fails with a network error that
  isn't retryable and carries its key, where `net/http` used to resend it. This holds only while
  the origin's support is unknown or not honoured: once it advertises
  `Idempotency-Key-Honored`, `GetBody` stays and HTTP/2 resends such a create again.

On a bodiless create, the header name goes out as `idempotency-key` while support is
unconfirmed, because `net/http` recognises the key only under its canonical name. HTTP
header names are case-insensitive.

**Read-your-writes.** Once Fizzy ships its half, a write's response will carry a
`Fresh-After` token. The client keeps up to four for 15 seconds and sends them, with
`Cache-Control: no-cache`, on its GETs. A read answered by a lagging replica then
either waits for your write or says it didn't (`Freshness: stale`), and a stale answer
is never stored in the ETag cache. To confirm a write, read in the `require` freshness
mode: anything short of `Freshness: fresh` fails with a not-confirmed error instead of
handing you an old copy. Until the server sends tokens, `require` always fails, so use
it only where you would otherwise hold and re-read. `omit` sends no token, for
background pollers. The modes, the error types and the jar's handle for traffic the SDK
doesn't send are in the README, "Read-your-writes tokens".

Both mechanisms switch on by themselves as the server ships its halves. The README's
"Read-your-writes tokens" and "Idempotency keys" have the whole contract.

---

# v0.5.0

## Every SDK: a redirect answering a write is never followed

A POST, PUT, PATCH or DELETE answered by a same-origin 301, 302, 303, 307 or 308 now
fails with `api_error` carrying the 3xx status and the response's request id
(`X-Request-Id`). It is sent once, never retried, and nothing is sent to the
`Location`. Before, Go, TypeScript, Swift and Rust followed it: a 307 or 308 resent the
body to the `Location`, and a 301, 302 or 303 became a `GET` whose 200 came back as the
write's success though nothing was written. Ruby came back with an empty success (or a
`JSON::ParserError` where the operation decodes a body); Kotlin already threw.

- Reads (`GET`, `HEAD`) still follow same-origin redirects. Off-origin, userinfo and
  unparsable `Location`s are still the usage error, for every method.
- Each default executor returns a write's 3xx as its response (TypeScript's rejects it
  with that `api_error`), and the client maps it.
- TypeScript in a browser: a write's opaque redirect is a non-retryable `api_error`
  with no status, where it was a usage error.
- A request a default executor is handed on a loopback URL follows a read's redirect
  only within its own loopback origin (Go, TypeScript, Ruby, Swift, Rust). TypeScript's
  used to follow one back to the API origin; that is now refused.

## Executor conformance: three new cases and a 60 s case budget

The shipped suites gain `write-redirect-not-followed`, `error-keeps-stored` and
`redirected-read-whole`. An app executor now fails if it follows a write's redirect,
stores a 5xx over a good copy or drops its copy on one, serves a stored copy other than
the bytes the server sent, or keeps a redirect's empty body as a 200.

- Go: `executortest.CheckWith` and `RunWith` take `WithCaseTimeout(d)`; each case has
  one 60 s deadline (`DefaultCaseTimeout`) where each call had its own 30 s.
  `Check` and `Run` are unchanged.
- TypeScript: `caseTimeoutMs` defaults to 60000 (was 30000),
  `EXECUTOR_CONFORMANCE_CASE_TIMEOUT_MS`.
- Ruby: `case_timeout:` defaults to 60 (was 30), `DEFAULT_CASE_TIMEOUT`.
- Kotlin: `check(caseTimeout) { … }` and `run(caseTimeout) { … }` (Kotlin or
  `java.time.Duration`); the default is 60 s (was 15 s),
  `ExecutorConformance.DEFAULT_CASE_TIMEOUT`.
- Swift and Rust bound no case.
- A retry rule must not resend the 504 answering an `only-if-cached` read (the
  existing `cache-miss` case counts it).

## Bearer members print as `[REDACTED]`

Access, session and pending-authentication tokens, the magic-link `code`, a webhook's
`signing_secret`, a device's push `token` and a push subscription's `auth_key` now
render as `[REDACTED]` wherever an SDK prints its own types (see SECURITY.md "Bearer
Members Render Redacted"). Values, wire encoding and equality are unchanged: read the
member, don't parse a printed value.

- Go: the generated types holding one (`AccessToken`, `PendingAuthentication`,
  `SessionAuthorization`, `RedeemMagicLinkRequest`, `Webhook`,
  `RegisterDeviceRequest`, `CreatePushSubscriptionRequest`), plus `fizzy.Credentials`,
  `fizzy.StaticTokenProvider` and `*fizzy.MagicLinkFlow`, implement `fmt.Formatter`
  and `slog.LogValuer`.
- Ruby: `Fizzy::Types` values show the member redacted in `inspect`, `to_s` and `pp`.
  Operations still answer Hashes, which show every value.
- Swift: `description`, `debugDescription` and `Mirror`. `FizzyError`'s printed forms
  show a 422's body as `<N bytes withheld>`; read `error.body` for the text.
- Kotlin: the generated data classes' `toString`, and `MagicLinkFlow`'s `MagicLinkRequest`
  and `MagicLinkSession`.
- TypeScript: `FizzyError.body` (a 422's response text) is no longer enumerable. Read
  it as `error.body`; it no longer appears in `util.inspect`, `console.log` or
  `{...error}`.
- **Rust, breaking:** `RegisterDeviceRequestContent::token` and
  `CreatePushSubscriptionRequestContent::auth_key` are now `SensitiveString` (were
  `String`). Build them with `.into()` from a `String` or `&str` and read them with
  `.expose()`.

## UpdateUser: `name` is optional, beside the new `avatar`

`UpdateUser` now carries `avatar`, the signed id of an upload (`uploads.upload`'s
`signedId`), so `name` is no longer required: an avatar-only update must not send a name,
since Fizzy answers 422 to a blank one. Send at least one of them; Fizzy answers 400 to
neither.

- **Rust:** `UpdateUserRequestContent::name` is `Option<String>` (was `String`). Wrap the
  value: `name: Some(name)`.
- Go, TypeScript, Ruby, Swift and Kotlin callers that pass a name compile unchanged.

---

# v0.4.0

## Swift: one product per service, a `FizzySDKCore` module, and `FizzyNotification`

The Swift package is split so an app links only the services it uses (a one-call app
that imports `FizzyPins` is about a third of what it was through `Fizzy`).

- **`import Fizzy` and the `Fizzy` product are unchanged**, apart from the rename
  below. Every service, model and helper is still reachable through them.
- **New products.** `FizzySDKCore` (client, auth, transport, errors, pagination),
  one `Fizzy<Service>` per service (`FizzyBoards`, `FizzyCards`, `FizzyPins`, ...),
  each re-exporting what its API is spelled in. `MagicLinkFlow` lives in
  `FizzySessions`. Depend on those instead of `Fizzy` to link less.
- **`Notification` is now `FizzyNotification`** (Swift only; the spec and the other
  SDKs keep `Notification`). Beside `import Foundation`, a bare `Notification` was
  ambiguous with Foundation's. `Fizzy.Notification`, or a bare `Notification` in a file
  without Foundation, now fails with a fix-it to `FizzyNotification`; in a file with
  Foundation the bare name means Foundation's type, so code that meant Fizzy's fails
  as a type mismatch. Rename it to `FizzyNotification`.
- **Never name a `FizzyShared…` module.** Models two or more services return live in
  internal modules that are not products and can move as the API changes; reach them
  through a service product or `Fizzy`.
- **`@testable import Fizzy` no longer reaches internals**, which now live in other
  modules: `@testable import FizzySDKCore` (or the service module) instead. Code that
  uses only the public API is unaffected.
- **`FizzyExecutorConformance`** now depends on `FizzySDKCore` and `FizzyBoards`
  rather than the whole SDK.

## CreateDirectUpload: the file goes under `blob`, and upload headers are a string map

The old request shape never succeeded against Fizzy (Rails reads `params.expect(blob: …)`
and answered 400), so no working caller breaks; code that built the request still has to
change to compile.

- **Request.** The four fields move under one `blob` member: Go
  `generated.CreateDirectUploadRequest{Blob: generated.DirectUploadBlob{...}}`, TypeScript
  `uploads.createDirect({ blob: { filename, content_type, byte_size, checksum } })`, Ruby
  `uploads.create_direct(account_id:, blob: { filename:, content_type:, byte_size:, checksum: })`,
  Swift `CreateDirectUploadRequest(blob: DirectUploadBlob(...))`, Kotlin
  `CreateDirectUploadBody(blob = DirectUploadBlob(...))`, Rust
  `CreateDirectUploadRequestContent { blob: DirectUploadBlob { .. } }`.
- **Response.** `DirectUpload` gains `signed_id` (what a card's `image` takes) and
  `attachable_sgid` (what an `<action-text-attachment sgid=…>` takes).
- **Headers.** `direct_upload.headers` is keyed by HTTP header name and carries every
  header the storage service signs (`Content-Type`, `Content-MD5`,
  `Content-Disposition`, `x-amz-meta-*`, …). The `DirectUploadHeaders` type with its
  `Content_Type`/`Content_MD5` members is gone; the field is now the string map each SDK
  already uses for `StringMap` (Go `map[string]string`, TypeScript
  `Record<string, string>`, Ruby `Hash`, Swift `[String: String]`, Kotlin `JsonObject`,
  Rust `BTreeMap<String, String>`). Send every entry on the PUT to `direct_upload.url`.

## A 422's message names the fields Fizzy rejected, in every SDK

A 422 (`validation`) now has the same message in all six SDKs, for any body Fizzy sends: the server's own non-empty
`error` string, then its `message` string; failing those, Rails' per-field errors
(`{"avatar": ["must be a JPEG, PNG, GIF, or WebP image"]}`), each written
`field: message, message` and joined with `; ` in sorted key order; failing that,
`Validation failed`. A list-valued `message` is read as a field. Each SDK still cuts the
message to 500 as it did before (bytes in Go and Ruby, characters elsewhere). A 400's
message is unchanged, but for Ruby (below).

The 422's response body is kept on the error for a caller that wants the fields as data:

- **Go.** `Error.Body` (`string`), empty for every other error and for a 422 over
  `MaxErrorBodyBytes`. A positional `fizzy.Error{...}` literal no longer compiles; name
  its fields.
- **TypeScript.** `FizzyError.body` (`string | undefined`). Through a service call it is
  the value openapi-fetch parsed, re-serialized as compact JSON (a number beyond
  JavaScript's safe range comes back rounded, a JSON string body comes back unquoted, and an
  empty one as `undefined`). Code that matched a 422's
  message against the status text (`"Unprocessable Entity"`) now sees the rendered message.
- **Ruby.** `ValidationError#body`. A 400 or 422 whose `error` (or, with no `error`,
  `message`) was a list used to raise `NoMethodError`; it is now a `ValidationError`, and
  a 400 takes the other key's string, or its default message. A body that isn't a JSON object
  no longer yields a message on a 400. A body your Faraday middleware already parsed
  (`conn.response :json`) is read as parsed, and kept as its JSON.
- **Kotlin.** `FizzyException.Validation.body`, a new last constructor parameter with a
  default, so Kotlin and Java source still compiles (`@JvmOverloads` keeps the explicit
  JVM constructors); code compiled against an older SDK that leaned on a default argument
  must be recompiled. `FizzyException.fromHttpStatus(422)`
  with no message now says `Validation failed`, not `Request failed (HTTP 422)`. A 422 whose body had both strings used to take
  `message` over `error`; `error` now wins.
- **Swift.** `FizzyError.body`, backed by a new last associated value on
  `.validation(message:httpStatus:hint:requestId:body:)`, which defaults to `nil` when you
  build one. A pattern that binds `.validation`'s values positionally needs a fifth:
  `case .validation(let message, _, _, _)` becomes `case .validation(let message, _, _, _, _)`.
  `case .validation:` is unchanged. `FizzyError.validation` used as a function value now
  takes five arguments.
- **Rust.** `Error::body()` already held it. A 422's `message()` used to be the fixed
  `"Validation failed"` with the server's text as the `hint()`, so `to_string()` read
  `Validation failed: Name can't be blank`. The rendered text is now the `message()`, a 422
  carries no hint, and `to_string()` reads `Name can't be blank`. A 422 body with both
  strings used to take `message` over `error`; `error` now wins.

## Path arguments are escaped as one segment each

Every SDK now percent-escapes each path argument, the account ID among them, as exactly
one path segment, and refuses an argument that cannot be one before anything is sent.
Before, Ruby, Swift and Kotlin interpolated arguments raw, so a value carrying `/`, `?`,
`#`, `%` or a space changed the request's path or query; Go and TypeScript escaped some
of those but not `.` and `..`, which a server or proxy resolves as dot segments.

- **All SDKs.** An empty, `.` or `..` path argument is a usage error (Go: an `*Error` with code `usage`;
  TypeScript: `FizzyError` code `usage`; Ruby: `Fizzy::UsageError`; Swift:
  `FizzyError.usage`; Kotlin: `FizzyException.Usage`; Rust: `Error::usage`), raised
  before any request. Each other value is escaped: Ruby, Swift, Kotlin, TypeScript and Rust
  keep only RFC 3986's unreserved characters (`A-Z a-z 0-9 - . _ ~`) raw; Go uses
  `url.PathEscape`, which also keeps sub-delimiters such as `!` and `*` raw. An ID that
  is already one segment (every ID Fizzy issues) is sent as before.
- **Go.** `Client.ForAccount` panics on `.` and `..` as it did on an empty ID.
- **TypeScript.** `createFizzyClient({ accountId })` and `forAccount` escape the account
  ID, and throw `FizzyError` (`usage`) for `""`, `.` or `..`. `accountId: ""` used
  to mean no account; omit the option instead. A `baseUrl` you pass is used as written.
- **Kotlin.** `forAccount` also refuses `.` and `..` with `IllegalArgumentException`,
  as it refuses a blank ID.
- **Rust.** `for_account` now accepts an ID carrying `/`, `?`, `#`, `%` or whitespace
  and escapes it, where it refused one; it still refuses `""`, `.` and `..`.

## Every typed SDK: card numbers are 64-bit

**Go, Kotlin, Swift, Rust types (breaking where the width is spelled).** Fizzy stores a
card's `number` as a bigint, numbered per account from the account's `cards_count`,
which is a bigint too. The spec now gives both 64 bits, so a card past 2,147,483,647 no
longer fails to decode, and its number can be passed back.

| SDK | Member | Before | After |
|---|---|---|---|
| Go | `generated.Card.Number`, `generated.ActivityEventable.Number`, `generated.NotificationCard.Number` | `int32` | `int64` |
| Go | `generated.AccountSettings.CardsCount` | `int32` | `int64` |
| Kotlin | `Card.number`, `ActivityEventable.number`, `NotificationCard.number`, `AccountSettings.cardsCount` | `Int` | `Long` |
| Swift | `Card.number`, `NotificationCard.number`, `AccountSettings.cardsCount` | `Int32` | `Int` (64-bit) |
| Swift | `ActivityEventable.number` | `Int32?` | `Int?` |
| Rust | `Card::number`, `NotificationCard::number`, `AccountSettings::cards_count` | `i32` | `i64` |
| Rust | `ActivityEventable::number` | `Option<i32>` | `Option<i64>` |
| Rust | every `card_number` parameter of the cards, comments, reactions and steps services | `i32` | `i64` |

The service parameters already took 64 bits in Kotlin (`Long`) and Swift (`Int`), so a
number read off a card now passes straight back there without a conversion; Go's take a
string, as before (`strconv.FormatInt(card.Number, 10)`).
Code storing one in a 32-bit variable needs widening (`int64(x)`, `x.toLong()`,
`Int(x)`, `i64::from(x)`); a literal needs no change. Ruby's `Integer` was already wide
enough, and TypeScript's `number` holds every card number below 2^53 exactly.

## Every SDK: the default base URL is `https://app.fizzy.do`

**Behaviour change for clients built without a base URL.** Fizzy serves its API at
`https://app.fizzy.do`. The SDKs defaulted to `https://fizzy.do`, the marketing site,
which answers every path with a redirect to `www.fizzy.do`. Every SDK refuses to carry
credentials across that redirect, so a client on the default reached no API at all. The
default is now `https://app.fizzy.do` in every SDK and in the magic-link flows, and the
constants change with it: Go's `DefaultConfig().BaseURL`, Ruby's
`Fizzy::Config::DEFAULT_BASE_URL`, Swift's `FizzyConfig.defaultBaseURL`, Kotlin's
`FizzyConfig.DEFAULT_BASE_URL` and Rust's `DEFAULT_BASE_URL`. A client given a base URL
is unaffected.

## Every SDK: plain HTTP to listed development hosts

**Additive.** A client can name development hosts that may use plain `http://` the way
`localhost` may, so an app, the CLI or an MCP server can reach a Fizzy on the LAN or a
self-hosted development box (`http://fizzy.10.0.1.1.nip.io:3006`) that no localhost form
covers. Nothing changes until you set it, and it is read from code alone, never from the
environment: set it only in development builds.

| SDK | Client | Magic-link sign-in |
|---|---|---|
| Go | `fizzy.WithDevelopmentHTTPHosts("fizzy.10.0.1.1.nip.io")` | `fizzy.WithMagicLinkDevelopmentHTTPHosts(...)` |
| TypeScript | `createFizzyClient({ developmentHttpHosts: ["fizzy.10.0.1.1.nip.io"], ... })`, and `defaultExecutor({ developmentHttpHosts })` | `developmentHttpHosts` in the flow's options |
| Ruby | `Fizzy.client(development_http_hosts: [...])` or `Fizzy::Config.new(development_http_hosts: [...])` | `Fizzy::MagicLinkFlow.new(development_http_hosts: [...])` |
| Swift | `FizzyConfig(developmentHTTPHosts: ["fizzy.10.0.1.1.nip.io"], ...)` | `developmentHTTPHosts:` on `MagicLinkFlow.init` and `resume` |
| Kotlin | `FizzyClient { developmentHttpHosts = setOf("fizzy.10.0.1.1.nip.io") }` (`FizzyConfig.developmentHttpHosts`) | `MagicLinkFlow(developmentHttpHosts = ...)` |
| Rust | `Client::builder(config).development_http_hosts(["fizzy.10.0.1.1.nip.io"])` | `MagicLinkFlow::from_builder(builder)` with that builder |

Each entry is a bare host, matched exactly and case-insensitively, on any port; a listed
host does not admit its subdomains, and a malformed entry fails construction as a usage
error (Kotlin: `IllegalArgumentException`; Swift: a precondition failure; Go: a panic). It exempts those hosts from HTTPS only, never
from a same-origin check. See [SECURITY.md](SECURITY.md#development-hosts).

The new parameter is defaulted everywhere, so source that doesn't name it compiles
unchanged, with two exceptions: Kotlin code compiled against the old `FizzyConfig` or
`MagicLinkFlow` constructors must be recompiled, and Swift code that names an old full
signature (a function value or selector-style reference to `FizzyConfig.init`, the
`MagicLinkFlow` initializer, or `MagicLinkFlow.resume(pendingToken:baseURL:userAgent:transport:)`)
names the new one, with `developmentHTTPHosts:` in it.

Two behaviour changes come with it:

- **Go.** An absolute `http://` URL passed where a path is accepted (a raw `Get`, a
  `Page.Next`) was refused outright. One on the client's own origin is now accepted when
  that origin is `localhost` or a listed host, as an `https://` one on the same origin
  already was. Any other origin is still refused.
- **TypeScript.** `client.forAccount(id)` rebuilt the client on `https://fizzy.do`
  whatever `baseUrl` it was made with, so a client on a self-hosted or development
  Fizzy sent its token to the hosted one. It now keeps the configured server, with the
  new account in place of the old one: the `accountId` the client was made with, or,
  for a client scoped by its base URL alone (`https://fizzy.example/123`), the base
  URL's last path segment when it is a Fizzy account id (all digits).
- **TypeScript.** `new MagicLinkFlow(options)` and `MagicLinkFlow.resume` now refuse an
  `http` base URL that is neither localhost nor listed, and a malformed development host,
  with `usage` when called, where the refusal used to come from the first step. The flow
  keeps its own copy of the options, so changing the object afterwards changes nothing.

## Every SDK: optional request booleans send `false`

**Go (breaking).** Go typed every optional boolean of a request body as a plain `bool`
tagged `omitempty`, so `false` never reached the wire: a board could not be closed to
its members with `all_access: false`, nor a step reopened with `completed: false`. They
are now `*bool`, omitted only when nil.

| Field | Before | After |
|---|---|---|
| `generated.CreateBoardRequest.AllAccess`, `generated.UpdateBoardRequest.AllAccess` | `bool` | `*bool` |
| `generated.CreateStepRequest.Completed`, `generated.UpdateStepRequest.Completed` | `bool` | `*bool` |

Set one with a pointer (`v := false; req.AllAccess = &v`). Response models keep plain
`bool`s. The other SDKs already sent `false` (optional `Bool?`/`Option<bool>`/an
absent key), and a conformance case per field now holds all six to it, with the
notification tray's `include_read=false` query flag.

## Every SDK: publishing a board returns it

**Breaking where the result was ignored by type.** Fizzy answers `POST
/boards/{id}/publication.json` with 201 and the board, carrying its new
`public_url`. The SDKs discarded it; they now return it.

| SDK | Before | After |
|---|---|---|
| Go | `Boards().Publish(ctx, id) (*Response, error)` | `(*generated.Board, *Response, error)` |
| TypeScript | `boards.publishBoard(id): Promise<void>` | `Promise<Board>` |
| Ruby | `boards.publish_board` returned `nil` | returns the board hash |
| Swift | `boards.publishBoard(...)` returned `Void` | returns `Board` (a call that ignores it warns: `_ = try await ...`) |
| Kotlin | `boards.publishBoard(id): Unit` | `Board` |
| Rust | `boards().publish(id) -> Result<(), Error>` | `Result<Board, Error>` |

A fake of the generated Swift protocol or Kotlin interface must return a board too.

## Every SDK: updating a board can return no board

**Breaking in TypeScript, Swift, Kotlin and Rust types, and in Go, where the board can now be `nil`.** Fizzy answers `PATCH
/boards/{id}.json` with 204 and no body when the update removes the caller's own access to
the board (say, `all_access: false` with a `user_ids` list that leaves them out; turning
off `all_access` alone keeps the existing memberships). That
is a success. Ruby, Swift, Kotlin and Rust failed it as an empty or undecodable body, Go
returned a zero-valued board, and TypeScript resolved `undefined` under a `Board` type. They now return no board for it, and the board
as before on a 200.

| SDK | Before | After |
|---|---|---|
| Go | `Boards().Update(...)` returned a zero-valued `*generated.Board` on the 204 | same signature; the board is `nil`, with a nil error. Check it before use |
| TypeScript | `boards.update(...): Promise<Board>`, resolving `undefined` on the 204 and on an empty 200 | `Promise<Board \| undefined>`, `undefined` on the 204 only; an empty 200 is an `api_error` |
| Ruby | `boards.update` raised on the empty body | returns `nil` |
| Swift | `boards.update(...) -> Board` | `-> Board?` |
| Kotlin | `boards.update(...): Board` | `Board?` |
| Rust | `boards().update(...) -> Result<Board, Error>` | `Result<Option<Board>, Error>` |

A fake of the generated Swift protocol or Kotlin interface returns `Board?` too. A 200
with an empty body is an error everywhere. The spec marks the operation with
`x-fizzy-no-content-success`, and a conformance case holds all six to it.

## Every SDK: webhooks list pages

**Breaking in Go, Swift, Kotlin and Rust signatures.** Fizzy pages `GET
/boards/{id}/webhooks.json` (Link headers) like every other list, and the SDKs read only
its first page. `ListWebhooks` is now paginated, with a single-page sibling, as
`ListWebhookDeliveries` already was.

| SDK | Before | After |
|---|---|---|
| Go | `Webhooks().List(ctx, boardID)` | `List(ctx, boardID, path)` (`""` for the first page; `GetAll`/`FollowPagination` walk the rest, as for every paged list) and `ListPage(ctx, boardID, path, continuation)` |
| TypeScript | `webhooks.list(boardId, requestOptions?)` | `list(boardId, options?, requestOptions?)`: pass request options third (`list(boardId, undefined, requestOptions)`), or plain JavaScript drops them silently; `listPage(boardId, options?)` |
| Ruby | `webhooks.list` returned an array | returns a lazy enumerator over every page; `list_page(continuation:)` |
| Swift | `webhooks.list(accountId:boardId:) -> [Webhook]` | `-> ListResult<Webhook>`, with `options:`; `listPage(...)` |
| Kotlin | `webhooks.list(boardId, requestOptions): List<Webhook>` | `ListResult<Webhook>`, with `options` before `requestOptions` (pass `requestOptions =` by name); a `WebhooksApi` fake overrides the new signature; `listPage(...)` |
| Rust | `webhooks().list(id) -> Result<Vec<Webhook>, Error>` | `Result<Page<Vec<Webhook>>, Error>`; `list_page(...)` |

## Cancellation, construction and cookies (executor follow-ups)

- **TypeScript.** A `client.raw` call's `signal` reaches an app executor as
  `ExecutorRequest.signal`, so aborting it cancels as a generated call's does.
  `ExecutorRequest.signal` is the request's signal when the call passed none in its
  request options (one that never aborts, for a call with no signal at all).
- **Ruby.** `MagicLinkFlow.new(executor:)` refuses a non-callable executor, or one beside
  `faraday:`, with `UsageError` when it is built, as `Client` does, rather than with a
  `NoMethodError` on the first send. A 401's token refresh now belongs to the request
  that refreshed: concurrent requests on one default executor no longer cancel or take
  each other's replay.
- **Swift.** `URLSessionTransport()` (the default transport) sends over the SDK's own
  session instead of `URLSession.shared`: no cookie store (a cookie in
  `HTTPCookieStorage.shared` no longer rides beside the auth strategy's credential, and a
  `Set-Cookie` is not stored), no credential storage (a credential in
  `URLCredentialStorage.shared` no longer answers an auth challenge) and no `URLCache`, so SDK requests no longer read or fill
  `URLCache.shared`, and a `URLProtocol` registered with `URLProtocol.registerClass` (a test
  stub, a network inspector) no longer sees them. `URLSessionTransport(session:)` keeps the
  session you pass as it is; pass `.shared` for the old behavior. It no longer has a
  default argument, so an initializer stored as a value (`URLSessionTransport.init`) is
  ambiguous: write `URLSessionTransport.init(session:)`.

## Kotlin: the CIO engine is a separate artifact

`com.basecamp:fizzy-sdk` no longer depends on Ktor's CIO engine. It depends on the Ktor
client API only, so an Android app that uses OkHttp no longer gets a second engine beside
its own. The engine moved to a new artifact, `com.basecamp:fizzy-sdk-cio`, published with
every release at the same version.

Code that builds a `FizzyClient`, a `DefaultExecutor` or a `MagicLinkFlow` without
`engine`, `httpClient` or `executor` now needs an engine on the classpath. Without one it
fails when the client is built, with an `IllegalStateException` naming the fix, where
before it worked. Pick one:

| You have | Change |
|---|---|
| A JVM app relying on the bundled engine | `implementation("com.basecamp:fizzy-sdk-cio:VERSION")` in place of `fizzy-sdk` (Maven: `fizzy-sdk-cio-jvm`) |
| An app with its own Ktor engine | nothing, or set `engine = OkHttp.create { ... }` to say which one |
| An app passing `engine`, `httpClient` or `executor` | nothing |

The SDK also no longer depends on `ktor-client-content-negotiation` or
`ktor-serialization-kotlinx-json`, which it never used. Code of yours that used them
through the SDK must declare them itself.

The SDK now asks for kotlinx.serialization 1.12.0 (it asked for 1.13.0) and Ktor 3.6.1,
its tested floors, and depends on the `io.ktor:ktor-bom` platform at that floor. An app's
own versions at or above those win; an app upgrading Ktor past the floor declares
`platform("io.ktor:ktor-bom:<version>")` at its own version so the modules move together.
Its classes are Java 17 bytecode whatever JDK builds them.

## Kotlin: every response is typed

**Kotlin (breaking).** `miscellaneous.joinCode()` (GetJoinCode) returns the generated
`JoinCode` model instead of `JsonElement`, as Swift's `joinCode(accountId:)` already
does. It was the one Kotlin operation with a response body that wasn't typed. Every other
operation's return type is unchanged.

| Method | Before | After |
|---|---|---|
| `MiscellaneousService.joinCode()` | `JsonElement` | `JoinCode` |

- Read the members instead of navigating JSON: `joinCode.code`, `.url`, `.usageCount`,
  `.usageLimit`, `.active`. Kotlin can't overload on return type, so there is no shim;
  code that reads the result as `JsonElement` stops compiling.
- A body missing `code` or `url` now fails as `FizzyException.Api` ("Malformed response
  body"), where the `JsonElement` accepted anything.
- An absent `usage_count`, `usage_limit` or `active` reads as `0L`, `0L` or `false`,
  the Kotlin models' default for an optional scalar. Swift's model reads them as `nil`.
- The generator now refuses to emit an operation whose response resolves to no model, so
  no later spec change can bring back an untyped return.

## Every typed SDK: join code counters are 64-bit

**Go, Kotlin, Swift, Rust, TypeScript types (breaking where the width is spelled).**
Fizzy stores a join code's `usage_count` and `usage_limit` as bigints and accepts a
`usage_limit` up to 10,000,000,000, so the spec now gives both, and UpdateJoinCode's
`usage_limit`, 64 bits. Before, a 32-bit model refused a valid read past 2,147,483,647
(Kotlin's typed `joinCode()` would have thrown on it), and the request couldn't spell
such a limit.

| SDK | Member | Before | After |
|---|---|---|---|
| Go | `generated.JoinCode.UsageCount`, `.UsageLimit`, `generated.UpdateJoinCodeRequestContent.UsageLimit` | `int32` | `int64` |
| Kotlin | `JoinCode.usageCount`, `.usageLimit` | — (was `JsonElement`) | `Long` |
| Kotlin | `UpdateJoinCodeBody.usageLimit` | `Int` | `Long` |
| Swift | `JoinCode.usageCount`, `.usageLimit` | `Int32?` | `Int?` (64-bit) |
| Swift | `UpdateJoinCodeRequest.usageLimit` | `Int32` | `Int` |
| Rust | `JoinCode::usage_count`, `::usage_limit` | `Option<i32>` | `Option<i64>` |
| Rust | `UpdateJoinCodeRequestContent::usage_limit` | `i32` | `i64` |

Code passing an `Int32`/`Int`/`i32` value needs a widening conversion (`Int(x)`,
`x.toLong()`, `i64::from(x)`, `int64(x)`); a literal needs no change. Ruby's `Integer`
was already wide enough. TypeScript's `number` holds any `usage_limit` Fizzy accepts exactly;
like every integer the TypeScript SDK decodes, a count past 2^53 loses precision.

## Cache policy

One request-options value is now the SDK's own: the **cache policy** (README, "Cache
policy"). Calls without it behave as before, with the ETag cache changes below.

- **Every SDK: ETag cache keys changed.** An entry is keyed on the URL and every
  credential header the auth strategy sets, each by name and value, where it used to
  take one of `Authorization` or `Cookie`. Existing entries miss once. Go's and Rust's
  file caches leave the old files on disk; delete the cache directory to reclaim them.
- **Every SDK with a store: a walk's later pages use it too**, as the first page did, and
  an entry is dropped on 401, 403, 404 and 410.
- **Go.** `RequestOptions` gains `CachePolicy` and `CacheEntry` gains `URL`, so an
  unkeyed composite literal of either needs the new field. `Cache.Key`'s third argument
  is now the request's credential identity, so a key built from a bare token no longer
  matches the SDK's. A cache-only read still runs the auth strategy, to find its key.
- **Ruby.** `Fizzy::Client.new(cache: Fizzy::Cache.new(...))` turns the ETag store on.
  `Fizzy::Cache` existed before but nothing used it. It is refused beside `executor:`.
- **Kotlin.** `FizzyClient { enableCache = true }` now turns the ETag store on; it used to
  do nothing.
- **Rust and Ruby: the key includes the SDK's own `User-Agent` and `Accept`**, along with any
  header on the request before the auth strategy runs (in Go and Rust, every header an app
  executor hands the default executor). An SDK upgrade, or a changed `User-Agent`, starts
  from a cold cache.
- **Rust.** The crate root exports `CachePolicy`, which a glob import of `fizzy_sdk::*`
  brings in beside any `CachePolicy` of your own.

## Request executor

A client can now send every request through an app's **request executor**
(README, "Request executor"). Clients built without one behave as before, except for
the cache-miss mapping below.

- **Every SDK: new error code `cache_miss`, exit code 11.** A 504 answering a request
  that carried `Cache-Control: only-if-cached` is `cache_miss` and is never retried. It
  used to be a retryable `api_error`. An exhaustive match over the error type needs the
  new case: Swift `FizzyError.cacheMiss`, Kotlin `FizzyException.CacheMiss`, Rust
  `ErrorCode::CacheMiss`.
- **Every SDK: `ExecutorRequest` gains `skipAuth`** (`SkipAuth` in Go, `skip_auth` in Ruby
  and Rust). `MagicLinkFlow` sets it on every request, and the default executor then sends
  without its auth strategy. An app executor that adds its own credentials should send
  none on such a request. Code that builds an `ExecutorRequest` positionally, or matches
  every field, needs the new field.
- **Go.** `fizzy.NewClient` panics if `WithExecutor` is given alongside a custom
  transport or the cache, as it does for other construction errors.
  `NewMagicLinkFlow` and `ResumeMagicLinkFlow` take an optional `WithMagicLinkExecutor`.
- **TypeScript.** `createFizzyClient({ executor })` refuses `fetch` and `enableCache` beside
  it, and a call's `configure` is refused under an executor (the executor owns the native
  request). `MagicLinkFlowOptions` gains `executor`. A PATCH whose operation is
  idempotent is now retried by the default executor too, and an executor sees
  `idempotent: true` for it. A failure to send is a `network` error whose message names
  only the error's kind and code; its `cause` is no longer the transport's error.
- **Ruby.** `Fizzy::Client.new(executor:)` refuses `faraday:` beside it. An
  executor-backed `MagicLinkFlow` now puts `Cookie: pending_authentication_token=…` on
  RedeemMagicLink itself. An executor that added that cookie should stop. The default
  executor resends only an idempotent request.
- **Swift.** `MagicLinkFlow` takes an executor. The default stack sends credentials only
  to the API origin (loopback excepted), and its ETag cache steps aside for a request that
  carries its own `Authorization`, `Cookie` or validator, which then gets the raw 304.
- **Kotlin (binary).** `MagicLinkFlow` gains a trailing `executor` parameter and
  `requestOptions` on each call. `FizzyClient { executor = … }` refuses `httpClient`,
  `engine` and `enableCache`. The cross-origin pagination error now names only the
  link's origin.
- **Rust (breaking).** `ClientBuilder::executor` refuses a cache. A reqwest timeout is now a
  retryable `network` error. An app executor's own error comes back as a non-retryable
  `network` error; read it with `executor_error()`. `on_request_end` fires when an executor call is dropped.

## Per-call request options

Every generated operation, page sibling and walk takes per-call request options (README,
"Request options"): opaque values the SDK hands to your transport unread, extra headers,
and a `configure` hook. Calls made without them behave as before.

- **Rust (breaking).** The raw verbs' `RequestOptions { no_retry, idempotent }` is renamed
  `RetryOptions`, with the same fields and builder methods. `get_with`, `post_with` and the
  other raw `*_with` verbs take `&RetryOptions`. `RequestOptions` is now the per-call
  options type: `client.with_request_options(...)` and `account.with_request_options(...)`
  return a client whose every call carries it, and `HttpClient` gains
  `send_with_options`, defaulting to `send`, so existing implementations still compile.
- **Kotlin (binary).** Every generated method gains a trailing
  `requestOptions: RequestOptions = RequestOptions.Default`. Source compatible; callers
  must recompile.
- **Ruby.** Every generated method takes `request_options:`, and a test double standing
  in for `Fizzy::Client` under a generated service must accept a
  `request_options:` keyword on `get`, `post`, `put`, `patch`, `delete`, `post_raw`,
  `paginate` and `read_page`. `Fizzy::Client.new(faraday: ->(conn) { ... })` installs your
  own middleware or adapter.
- **TypeScript.** Every generated method takes an optional trailing `requestOptions`.
  `BaseService.fetchPage` gains an optional `requestOptions` parameter; subclasses
  that override it must accept it. A service you construct yourself over `client.raw`
  now fetches later walk pages through that client (its auth, transport and options);
  it used to fetch them with the global `fetch` and no credential. A service over an
  openapi-fetch client that `createFizzyClient` didn't build takes only `signal`: a call
  carrying `values`, headers or `configure` is refused with `usage` before anything is sent.
- **Swift.** Every generated method takes `requestOptions: RequestOptions = .init()`.
  `Transport` gains `data(for:requestOptions:)` with a default, so existing transports
  still compile.
- **Go.** No signature changes: attach options with `fizzy.WithRequestOptions(ctx, ...)`.
- **Go, Ruby and TypeScript (breaking): requests off the API origin are refused.** A raw
  call or walk whose URL is an absolute URL on another origin (Go, Ruby), or a raw
  openapi-fetch call with a per-call `baseUrl` on another origin (TypeScript), now fails
  with `usage` before anything is sent. It used to go out carrying the client's
  `Authorization` or session `Cookie`. A URL with a username or password in it is refused
  the same way, and localhost has no exception. Rust already refused these; Swift and
  Kotlin take paths only. Fetch a foreign URL, such as a storage download, with your own
  HTTP client.
- **Every SDK.** A caller header naming `Authorization`, `Cookie`, `User-Agent`, `Accept`,
  `Content-Type` or a transport header is refused as `usage` before anything is sent. A
  call that carries caller headers bypasses the ETag cache for that call.

## Typed instants and open enums

`openapi.json` now says which strings are instants and which status and role
fields are enums, and every SDK types them from that instead of from field
names.

- **Instants.** 29 members carry `format: date-time`: every `created_at`,
  `updated_at`, `last_active_at` and `read_at` Fizzy renders, plus the
  `created_at` (and CreateCard's `last_active_at`) a caller may send on
  CreateCard, UpdateCard and CreateComment.
- **Open enums.** Seven response-side sets, each from the Fizzy model that
  declares it:

  | Enum | Values | Fields |
  |---|---|---|
  | `CardStatus` | drafted, published | `Card.status`, `ActivityEventable.status`, `NotificationCard.status` |
  | `UserRole` | owner, admin, member, system | `User.role`, `BoardAccessUser.role` |
  | `BoardInvolvement` | access_only, watching | `BoardAccessUser.involvement` |
  | `ExportStatus` | pending, processing, completed, failed | `DataExport.status`, `AccountExport.status` |
  | `WebhookDeliveryState` | pending, in_progress, completed, errored | `WebhookDelivery.state` |
  | `AccessTokenPermission` | read, write | `AccessToken.permission` |
  | `BundleEmailFrequency` | never, every_few_hours, daily, weekly | `NotificationSettings.bundle_email_frequency` |

  Open means a value Fizzy adds later still decodes, keeps its exact string,
  and is sent back unchanged, in every SDK. (Go leaves an empty value of an
  optional enum out on re-encode, as it does any empty optional string.) Code that switches over one needs a
  default branch.
- **Unchanged:** request inputs that take one of these values (`role`,
  `permission`, `involvement`, `bundle_email_frequency`) stay strings.
- **For readers of `openapi.json`:** each enum schema is written as
  `anyOf: [{type: string, enum: [...]}, {type: string}]` with
  `x-fizzy-open-enum: true`, so third-party generators decode an unknown
  value. A tool that read a top-level `enum` off a schema will find it inside
  the first `anyOf` branch.

### Go

- Every instant on a response model changes from `string` to `time.Time`
  (`CreatedAt`, `UpdatedAt`, `LastActiveAt`, `ReadAt`). Use the value
  directly; for the old string, `t.Format(time.RFC3339Nano)`.
- Optional instants (`Card.LastActiveAt`, `Notification.ReadAt`,
  `Webhook.UpdatedAt`, `ActivityEventable.CreatedAt/UpdatedAt/LastActiveAt`)
  are the zero `time.Time` when absent or null. Replace `x == ""` with
  `x.IsZero()`. They are tagged `omitzero`, so they re-encode as absent, never
  as `0001-01-01T00:00:00Z`.
- `CreateCardRequestContent.CreatedAt`/`LastActiveAt`,
  `UpdateCardRequestContent.CreatedAt` and
  `CreateCommentRequestContent.CreatedAt` change from `string` to
  `time.Time`; an unset one is left out of the body.
- A malformed instant in a response now fails the read with the JSON decode
  error (`*time.ParseError`). Before, it decoded as a string.
- The enum fields change from `string` to named string types in
  `generated` (`generated.CardStatus`, …), with `<Type><Value>` constants
  (`generated.CardStatusPublished`) and `Valid()`. Comparing with an untyped
  literal (`card.Status == "published"`) still compiles; a typed `string`
  variable needs a conversion: `generated.CardStatus(s)` or
  `string(card.Status)`.

### TypeScript

- Instants stay ISO 8601 strings.
- The enum fields go from `string` to open unions, e.g.
  `"drafted" | "published" | (string & {})`. Reading into a `string` and
  comparing with literals still compile. Constants are exported from the
  package root (`CardStatus.Published`, `UserRole.Admin`, …).
- `RawClient` is typed over `WirePaths` (open enums as plain `string`)
  instead of `paths`. If you build your own openapi-fetch client, write
  `createClient<WirePaths>`: openapi-fetch turns the widened unions in
  `paths` into objects carrying String's methods, which don't assign to
  `string` or to the SDK's models.

### Ruby

- Service responses are unchanged: Hashes, with instants and enum values as
  the strings the server sent.
- `Fizzy::Types::<Type>.from_json` now decodes every `format: date-time`
  member to `Time` (was `String`), request types included, and raises
  `ArgumentError` on a malformed instant (it used to pass the value through).
  Drop your own `Time.parse`; use `x.created_at.iso8601(3)` where you need the
  string (plain `iso8601` drops the milliseconds).
- New constants modules `Fizzy::Types::CardStatus`, `UserRole`, … with one
  constant per value plus `ALL`. Members stay Strings:
  `card.status == Fizzy::Types::CardStatus::PUBLISHED`.
- New `Type#to_wire` (a Hash in JSON form, nil members left out) and
  `Type#to_json`, which write instants as RFC 3339.

### Swift

- Instants are `Date` (`Date?` when optional) on 25 response members, coded
  by each model itself with a strict RFC 3339 parser, whatever date strategy
  your `JSONDecoder` sets. Re-encoded models write UTC with milliseconds
  (`2026-03-25T03:30:00.123Z`), not the server's spelling.
- A malformed instant in a response now throws `DecodingError.dataCorrupted`
  naming the key.
- The enum fields are `RawRepresentable` structs (`CardStatus`, …) with a
  `static let` per known value, `isKnown`/`isUnknown`, and an
  `init(rawValue:)` that never fails. Compare with constants
  (`card.status == .published`) or read `.rawValue`;
  `card.status == "published"` no longer compiles.
- Memberwise initializers of these models take `Date` and the enum types.
- Request bodies are unchanged: their `createdAt` stays `String`.

### Kotlin

- Response instants are `kotlin.time.Instant` (`Instant?` when optional),
  read through `WireInstantSerializer`. On the JVM, `.toJavaInstant()` gives
  `java.time.Instant`; `toString()` is UTC with `Z`.
- The enum fields are final classes (`CardStatus`, …) with `@JvmField`
  constants (`CardStatus.PUBLISHED`), `isKnown`, and `.value` for the raw
  string. Build one with `CardStatus("x")` in Kotlin or `CardStatus.of("x")`
  in Java. Use `when` with an `else`.
- A 2xx body the models can't read (malformed JSON, a missing required member,
  a malformed instant) now throws `FizzyException.Api` with the response's
  status and the `SerializationException` as its `cause`. It used to throw
  the raw `SerializationException`.
- Reads that returned `JsonElement` now return models:
  `listAccessTokens()` → `List<AccessToken>`, `createAccessToken()` →
  `AccessToken`, `createAccountExport()`/`accountExport()` →
  `AccountExport`, `accountSettings()`/`updateAccountEntropy()` →
  `AccountSettings`, `notificationSettings()` → `NotificationSettings`.
- Request bodies are unchanged: their `createdAt` stays `String`.

### Rust

- A field is `DateTime` (`jiff::Timestamp`) because `openapi.json` says
  `format: date-time`, no longer because its name ends in `_at`. Every field
  that was `DateTime` still is.
- The enum fields change from `String` to `#[non_exhaustive]` enums with a
  variant per value and `Unknown(String)` (`ActivityEventable::status` and
  `BoardAccessUser::involvement` are `Option<…>`). Match with a `_` arm, or
  use `.as_str()` where you compared strings; `is_known()`,
  `From<&str>`/`From<String>`, `Display` (the wire value) and `Default`
  (`Unknown("")`) are provided.
