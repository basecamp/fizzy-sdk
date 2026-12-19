# Fizzy Swift SDK

`FizzyClient`, its generated services, auth (bearer token, cookie session,
magic link), retry, the ETag cache, pagination and hooks. The
[repository README](../README.md) covers a first call; this file covers what is
specific to Swift.

## Products

The package is one library per service over a shared core, because an app links
whole Swift modules: Swift keeps every public declaration of a module it links,
so one `Fizzy` module cost every app every service and model whatever it called.

| Product | What it holds |
|---|---|
| `Fizzy` | Everything, re-exported. `import Fizzy` sees what it always did. |
| `Fizzy<Service>` (`FizzyBoards`, `FizzyCards`, `FizzyPins`, ...) | One generated service, its `client.<service>` and `account.<service>` accessors, and the models only it returns. Re-exports `FizzySDKCore` and every module its models live in, so `import FizzyPins` alone can name `FizzyClient`, `Card` and `User`. |
| `FizzySessions` | `SessionsService` and `MagicLinkFlow`. An app that never signs in by magic link doesn't link it. |
| `FizzySDKCore` | The client, auth strategies, transport, executor, errors, pagination, hooks, the webhook verifier. |
| `FizzyExecutorConformance` | The request executor conformance suite (below). |

Depend on the services you call to link only those, naming the SDK package the
way your manifest's `.package(...)` entry does (the conformance runner's
`.package(name: "Fizzy", path: …)`, say):

```swift
.product(name: "FizzyPins", package: "Fizzy"),
```

A one-call iOS app (Release, stripped) that imports `FizzyPins` adds about
525 KB; through `Fizzy` it adds about 1.4 MB. `make swift-size-check` holds
the first figure to a budget (`swift/SizeBudget/budget.json`).

A model that two or more services return lives in an internal
`FizzyShared…` module that each of those service products re-exports. Those
modules are not products, and which one holds a model can change as the API
does, so never name one: import the service, or `Fizzy`.

The generator places every source in a target (`swift/Sources/FizzyGenerator/TargetPlan.swift`)
and writes the table at the top of `Package.swift`. A new hand-written file
under `Sources/Fizzy` lands in `FizzySDKCore` unless `TargetPlan.swift` lists
it: under its service in `serviceHandWrittenSources` when it calls one
service, in `compositeTargets` when it calls several. `make swift-generate`
refuses a core file that names a service class and says which to use. That
check sees only `<Name>Service` class names: a core file that reaches a
service through its accessor (`client.uploads`) fails to compile instead, and
one that names a model only a service returns pulls that model into core,
which `make swift-size-check` reports as growth.

Fizzy's `Notification` model is `FizzyNotification` in Swift, so a bare
`Notification` beside `import Foundation` means Foundation's.

## Resolving Fizzy URLs

`resolveURL(_:origins:)` names the modeled read a Fizzy URL addresses (a pasted
card link, a notification's target), offline, by the route table generated from
the spec (`spec/url-resolution.md`). It sends nothing; read the resource with
the generated service and the ids it returns.

```swift
let account = client.forAccount("1234567")
switch try account.resolveURL(pastedURL) {
case .resource(let ref) where ref.kind == .card:
    let number = ref.int("cardNumber")!
    let card = try await account.cards.get(accountId: ref.accountId, cardNumber: number)
    if let commentId = ref.anchor {  // "#comment_<id>": the comment the page was scrolled to
        let comment = try await account.comments.get(accountId: ref.accountId, cardNumber: number, commentId: commentId)
    }
case .resource(let ref):
    break  // ref.kind and ref.operation name the read; ref.params its ids (Int or String), in order
case .otherAccount(let accountId):
    break  // route it to client.forAccount(accountId)
case .unrecognized, .foreign, .invalid:
    break  // not a modeled read: open it in a web view
}
```

`app.fizzy.do` and `fizzy.do` accept each other's URLs. Pass other origins,
such as a development Fizzy, as `origins: ["http://fizzy.localhost:3006"]`;
a malformed origin throws `FizzyError.usage`.

## Plain HTTP for a development host

The client requires an HTTPS base URL, except for localhost (`localhost`,
`127.0.0.1`, `::1`). To reach a development or self-hosted Fizzy over a LAN
name, such as from a physical device or another machine, name that exact host
in `developmentHTTPHosts`, behind your app's own development flag:

```swift
#if DEBUG
let config = FizzyConfig(
    baseURL: "http://fizzy.10.0.1.1.nip.io:3006",
    developmentHTTPHosts: ["fizzy.10.0.1.1.nip.io"]
)
#else
let config = FizzyConfig()
#endif
```

Set it only in debug builds; the SDK never reads it from anywhere but code
(no environment variable, no config file). Each entry is a bare host (no
scheme, port, path, userinfo or `*`), matched exactly and case-insensitively
against the host the URL parser reads, on any port: listing `fizzy.test`
does not admit `storage.fizzy.test`. It exempts those hosts from HTTPS only,
not from the same-origin checks: a request, pagination Link, continuation or
redirect to a different listed host is still refused, credentials go only to
the base URL's origin, and an https base never steps down to a listed http
host. It is the SDK's counterpart of App Transport Security's
`NSExceptionDomains` (and Android's `network_security_config`
`cleartextTrafficPermitted`); your app still needs its own ATS exception for
the same hosts.

A malformed entry traps when the config is built. An HTTP base URL on a host
not listed traps when the client is built, except through
`init(executor:…)`, which throws `FizzyError.usage`. A `DefaultExecutor`
checks its own configuration, so list the host in the config it is built
with too.

`allowInsecure: true` is the older, broad switch: it waives HTTPS for every
host, and with it on the list changes nothing. Prefer `developmentHTTPHosts`,
which waives it for the hosts you name alone.

`MagicLinkFlow` takes the same list, so a CLI can sign in to that Fizzy:

```swift
#if DEBUG
let flow = MagicLinkFlow(
    baseURL: "http://fizzy.10.0.1.1.nip.io:3006", userAgent: "my-app/1.0",
    developmentHTTPHosts: ["fizzy.10.0.1.1.nip.io"])
#endif
```

## Secrets in printed values

A member the spec marks as a bearer value (`x-fizzy-sensitive` with
`bearer: true`: an access token's `token`, a session's `sessionToken`, a
pending authentication's token, a webhook's `signingSecret`, a magic-link
`code`, a device's push `token` and a push subscription's `authKey`)
prints as `[REDACTED]` in `print`, string interpolation,
`String(reflecting:)` and `dump`, nested in arrays, optionals and
dictionaries too. The member keeps its value: reading it, encoding it and
comparing it are unchanged, and an empty or absent value prints as itself.

A `FizzyError.validation` prints its 422 body as its size
(`<64 bytes withheld>`), since a rejected write can echo a bearer value back;
`error.body` still returns the text. So a hook that logs what it is handed
logs no bearer value. A value you copy into a type of your own is yours to
render.

## Request options

Every generated operation, page sibling (`listPage` and friends) and
`MagicLinkFlow` step takes a trailing `requestOptions: RequestOptions = .init()`.
The empty default changes nothing: same requests, same headers.

```swift
enum Priority: RequestOptionKey { typealias Value = MyPriority }

let boards = try await client.boards.list(
    accountId: "12345",
    requestOptions: RequestOptions(headers: ["X-Request-Tag": "sync"])
        .with(Priority.self, .background))
```

The options reach your `Transport` on every request the call makes: each retry
attempt and every page a walk fetches.

```swift
final class MyTransport: Transport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) { … }

    func data(for request: URLRequest, requestOptions: RequestOptions) async throws -> (Data, URLResponse) {
        let priority = requestOptions[Priority.self]   // nil when the call set none
        …
    }
}
```

`data(for:requestOptions:)` has a default that forwards to `data(for:)`, so
an existing `Transport` keeps compiling and ignores the values.

- **Values** (`with(_:_:)`, the subscript, `value(for:)`) are keyed by
  `RequestOptionKey` types you declare. The SDK never reads them and never
  puts them on the wire; only your transport sees them. The one key the SDK
  reads is its own, `CachePolicy.Key` (below).
- **`headers`** are sent on every request of the call. `Authorization`,
  `Cookie`, `User-Agent`, `Accept` and `Content-Type` are the SDK's
  (compared case-insensitively; `Cookie` because `CookieAuth` carries the
  session in it). Naming one, a transport header (`Host`, `Content-Length`,
  `Transfer-Encoding`, `Connection`, `Keep-Alive`, `Upgrade`, `Expect`,
  `TE`, `Trailer`), a name that is not an HTTP token, two names differing
  only by case, or a value containing CR, LF or NUL is `FizzyError.usage`,
  thrown before any request is sent.
- **`configure`** runs on the `URLRequest` just before each send, after the
  SDK's headers and yours, from the SDK's copy each attempt (it never sees its
  own previous edit). It may change anything but the origin (scheme, host,
  port) and the method; changing either is `FizzyError.usage` and nothing is
  sent.
- A call with `headers` or `configure` bypasses the ETag cache: your
  `If-None-Match` gets your 304, not the SDK's stored body. Values alone
  leave the cache in play.
- **`CachePolicy.Key`** sets how a GET uses the cache: `.default`
  (revalidate), `.cacheOnly` (HTTP's `only-if-cached`) or `.networkOnly`
  (`no-cache`), as in `.init().with(CachePolicy.Key.self, .cacheOnly)`. It
  has no effect on any other method. With `enableCache` on, the ETag cache
  is the store: `.cacheOnly` is answered from it without sending anything,
  or is `FizzyError.cacheMiss` (not retryable), and `.networkOnly` goes to
  the origin with the stored validator, a 304 confirming the entry. A call
  with `headers` or `configure` steps the store aside, so under
  `.cacheOnly` it is a cache miss, nothing sent. An entry is removed on a
  401, 403, 404 or 410. With no store (the cache off, or an app executor),
  the policy goes out as `Cache-Control` on every request and page of the
  call, before your headers, so a `Cache-Control` of yours replaces it; your
  transport or executor still gets the key, and a 504 to `only-if-cached`
  is `FizzyError.cacheMiss`, never retried. Cached-then-fresh is two
  reads, which `observe` composes (below).
- Neither headers nor `configure` cross an origin: `URLSessionTransport`
  never follows a redirect off the API origin, and the SDK refuses one a custom
  transport hands back.
- `URLSessionTransport` follows only a read's redirect (GET or HEAD). A
  write's redirect (POST, PUT, PATCH, DELETE) is never followed, on the API
  origin either: a 307 or 308 would resend the write to a resource you never
  named, and a 301, 302 or 303 would turn it into a GET whose answer reads as
  the write's. The 3xx is the answer, `FizzyError.api` with its status and
  request id, sent once and not retried. A redirect off the origin, or to a
  URL carrying a user or password, is still `FizzyError.usage` for every
  method.
- A same-origin redirect `URLSessionTransport` follows is sent like the first
  request: from the SDK's request, with your headers, then `configure` over
  the hop's own URL, so a header `configure` signs or derives from the URL is
  the hop's. A `configure` that changes a request's or a hop's origin or
  method, or puts a user or password in its URL, stops the call with
  `FizzyError.usage`, nothing more sent. A custom `Transport` that
  follows redirects itself gets none of this: it is handed the first request
  only.

## Reading your own writes

Fizzy may answer a read from a database replica that trails the primary by a
moment, so a read sent right after a write may not show it yet. A server that
supports read-your-writes tokens answers a write with a short opaque
`Fresh-After` token; the SDK keeps it and sends it back on the client's reads
for the next 15 seconds, and the server answers those from data that reflects
the write. Fizzy sends no tokens today, and until it does nothing here
changes a request.

It is automatic. One jar per `FizzyClient`, in memory only:

- Every API-origin response's `Fresh-After` is captured, whatever the method
  and status. Each token is kept for its 15 seconds, and a newer one never
  replaces an older one; past four, the earliest received is dropped.
- Every GET and HEAD to the API origin carries the live tokens, oldest first,
  with `Cache-Control: no-cache` so no cache in between answers it from a copy
  stored before the write. Writes, cache-only reads and requests to any other
  origin carry none. A `Cache-Control` or `Fresh-After` you set per call
  replaces the SDK's.
- A response the server marks `Freshness: stale` is returned to you but never
  stored in the ETag cache, and a stale 304 answers from the stored copy
  without refreshing it.
- No `Freshness` answer drops a token: one the server could not use simply
  expires.

To make a read fail when the server did not confirm it reflects your writes,
ask for `require`. It throws `NotConfirmedError`, a separate type (so an
exhaustive `switch` over `FizzyError` still compiles), carrying the server's
`freshness` (`stale`, or `unknown` for any other answer or none) and the HTTP
status. It is never retried; keep the write's pending state, and read again with `require`
while a token is live. `omit` sends no token (a background poller);
`automatic` is the default.

```swift
do {
    let card = try await client.cards.get(
        accountId: accountId, cardNumber: number,
        requestOptions: .init().with(FreshnessMode.Key.self, .require))
} catch let error as NotConfirmedError {
    // error.freshness, error.httpStatus
}
```

On a walk under `require`, the first page not marked fresh fails it. A
cache-only read under `require` always fails (a store cannot confirm a
write), and against a server that sends no tokens, so does every `require`
read: it is opt-in for that reason.

The jar is reachable for traffic the SDK does not send (your own networking,
a web view, a token carried across processes):

```swift
let tokens = client.freshAfter.tokens()   // the live ones, oldest first
try client.freshAfter.absorb(token)       // one received elsewhere; a value that
                                          // is not a token throws .usage
client.freshAfter.clear()                 // drop them all
```

## Idempotency keys

Every POST of an operation that is not idempotent (a create, a comment, a
move) carries an `Idempotency-Key`: a quoted lowercase version 7 UUID, minted
at the call's first send, so every attempt of that call sends the same one.
An idempotent POST (`CloseCard`, `PublishBoard`, ...) carries none.

To make a create safe across an app restart (an outbox), mint your own
UUIDv7 when the write is first sent, persist it with the pending record, and
pass it on every send; it goes out exactly as given:

```swift
let key = pendingCard.idempotencyKey   // minted at first send, stored with the draft
let card = try await client.cards.create(
    accountId: accountId, req: CreateCardRequest(boardId: boardId, title: "Ship it"),
    requestOptions: RequestOptions(headers: ["Idempotency-Key": key]))
```

Your key is never quoted or unquoted. Only a value no header can carry as a
key (an empty one, one over 257 characters, or one with a character outside
printable ASCII, 0x20 to 0x7E) throws `.usage` before anything is sent.

The client learns from its API origin whether it honours keys: a response
carrying `Idempotency-Key-Honored: ?1`, to any request at any status, says it
does, and a 2xx without it says it doesn't. That is kept in memory per
client. While the origin honours keys, a create retries under its declared
retry policy (3 attempts on 429 and 503), network errors included, along with
a 409 `idempotency_in_progress` after its `Retry-After`; until then a create
is sent once. If a create's response is lost (a network error or timeout
after it may have been sent) before the client knows, it sends one
`GET /my/identity.json` to find out, and resends the create under the same
key only if that answer says keys are honoured. A status, a 500 included, is
the server's answer and sends no probe; nor does a call that could not resend
anyway (retries off, one attempt, cancelled, or a failure to connect at all).

A server that honours keys can refuse one. A 409 `idempotency_outcome_unknown`
or `idempotency_unreplayable`, or a 410 `idempotency_key_expired`, throws
`OutcomeUnknownError`: the create may or may not have happened. It carries the
`idempotencyKey` the request sent and the `httpStatus`, and is never retryable
(exit code 7). It is its own type, outside `FizzyError`, so your exhaustive
`switch` still compiles:

```swift
do {
    _ = try await client.cards.create(accountId: accountId, req: req, requestOptions: options)
} catch let error as OutcomeUnknownError {
    // Check whether it was created, or resend under error.idempotencyKey.
}
```

A 400 `idempotency_unsupported` to a key the SDK minted is sent once more
without one; to your own key it fails as any 400. Other errors a create fails
with are the `FizzyError`s they always were, with no key on them (a
`FizzyError` case can't gain one without breaking your `switch`), so pass
your own key if you need it after a failure. `FizzyError.network` stays
retryable by its case, even for a create the SDK would not resend.

Against today's Fizzy the changes on the wire are the `Idempotency-Key`
header on non-idempotent POSTs, which it ignores, and one
`GET /my/identity.json` after a create's ambiguous failure on a client that
has had no 2xx yet. No create is resent, and errors are the ones they were.

## Cached-then-fresh reads

`observe` reads twice and yields both: what the store holds, then what the
server says. Hand it any read that passes on the options it is given:

```swift
// True only if nothing else reads this board through `client` while it is
// observed; when unsure, leave it false and render every emission.
let soleReader = false
var renderedCache = false
for try await update in client.observe({ options in
    try await client.boards.get(accountId: "12345", boardId: "1", requestOptions: options)
}) {
    // Skip only a redraw of what is already on screen: the cached value.
    if update.source == .network, update.notModified, renderedCache, soleReader { continue }
    render(update.value)                                            // .cache, then .network
    renderedCache = update.source == .cache
}
```

The first pass runs under `CachePolicy.cacheOnly` and yields only if it
succeeds; the second runs under `.networkOnly` (replacing any policy in the
options you pass) and always yields, or ends the stream with its error after
any cache emission. The cache pass runs only when there is a store: the ETag
cache (`enableCache`), or an app executor (below), which answers it from its
own cache. With neither, `observe` yields once, from the network. Cancelling
the iterating task, or dropping the stream, cancels the request in flight.

A network emission's `notModified` says the bodies its value was built from
are what the store held when each GET was sent: every GET of the pass was a
304 the ETag cache answered, or, under an app executor, a 2xx it returned
with `ExecutorResponse.notModified` set. One fresh answer, a GET that failed,
one answered from the cache without a request, or a read that sent nothing
makes it false, and a cache emission is never `notModified`. Requests made
beneath a call don't count, only the call's own outcome: not those a client
makes inside your executor's `execute` or your auth strategy.

Those stored bodies are usually the cache emission's value, but another read
can refresh the store between the passes, and the network pass's 304 then
confirms the newer entry. So skip a redraw on a flagged emission only when
this stream's cache emission was rendered and nothing else wrote the store
meanwhile, as above; when unsure, render. The cache pass can also miss or
fail while the network pass still comes back all 304s, and then nothing is on
screen yet.

`observePages` does the same for a list, a page at a time, over a page
sibling:

```swift
for try await update in client.observePages({ continuation, options in
    try await client.boards.listPage(accountId: "12345", continuation: continuation, requestOptions: options)
}) {
    boards = update.pages.flatMap(\.items)
}
```

The cache pass yields the stored prefix of the walk (it stops at the first
miss, so a stored page 1 and a missing page 2 yield page 1); the network pass
yields the whole walk. Both stop after `maxPages`, and `complete` says
whether the last page read had no `next`, so a walk cut short is not
complete. The network emission's `notModified` counts every page's request,
and speaks for the bodies only: a 304 can carry a new `Link` or
`X-Total-Count`, so a flagged walk may have followed a different
continuation than the stored one. Take `next` and `totalCount` from the
network emission's pages even when it is `notModified`.

The ETag cache is the only cache on the default transport: `URLSessionTransport()`
sends over a session with no `URLCache`, where `URLSession.shared`'s would keep
the first 200 itself and answer the origin's 304 with it, so the ETag cache (and
`observe`'s `notModified`) never saw a 304. A request the ETag cache validates
skips the URLCache of a session you pass to `URLSessionTransport(session:)` too;
any other request is that session's to cache.

## Uploads

`client.uploads.upload` uploads a file in one call and returns an
`UploadedFile`: its `signedId` sets a card's image or a user's avatar
(`UpdateUserRequest(avatar:)`), and `richTextTag` (or
`richTextTag(caption:)`) is the `<action-text-attachment>` tag to put in a
description or comment body.

```swift
let file = try await client.uploads.upload(accountId: account, file: photoURL)
let tagged = try await client.uploads.upload(
    accountId: account, .data(pngData), filename: "chart.png",
    progress: { sent, total in print(sent, total) })
_ = try await client.comments.create(
    accountId: account, cardNumber: card,
    req: CreateCommentRequest(body: "See \(tagged.richTextTag(caption: "Q3"))"))
```

The source is `.data`, `.file` (streamed, never read whole), or
`.stream(length:open:)`, whose `open` must return a fresh stream over the same
bytes on every call: a one-shot stream is refused before any request, since the
SDK reads the source once for its `Content-MD5`, opens it once more to check it
can, and again for each send. Each send reads the source from byte zero and
sends exactly the length hashed (a longer source is cut there); the storage
service checks those bytes against the length and checksum the create was made
for and refuses others, with the error and its hint surfaced. A source that
ends short of the length, or fails a read, is a usage error and is not resent.
The content type defaults by the filename's extension.

The call hashes the file, creates a direct upload (the generated
`createDirect`, with your `requestOptions` and hooks), then PUTs the bytes to the
`direct_upload.url` the create answered. That PUT carries no credential, even
when the URL is on the API's own origin: no `Authorization`, no cookie, none of
your `requestOptions` headers. It never goes through a `RequestExecutor`, fires
no hooks and follows no redirect, and it rides `Transport.storageTransport`: by
default a bare session of the SDK's own, or for `URLSessionTransport(session:)`
one derived from your session's configuration without its default headers,
cookies, credential storage or cache. A client built with `executor:` takes
`storageTransport:` for it. The PUT is resent from the first byte on a network
error or 429, 502, 503 or 504 under the client's retry setting. It is bounded
wherever no bytes move, never as a whole, so a large file on a slow link still
goes: 40 seconds to connect (TCP, TLS and a proxy's `CONNECT` as one budget,
since URLSession reports none of them apart; an empty file, which reports no
progress, has the two minutes below to connect and be answered), and two
minutes in which no byte
of the file is taken, the storage service doesn't answer once the file is sent,
or its answer delivers no byte. A stall, or any of those bounds lapsing, is a
retryable `FizzyError.network` naming the phase (its cause a
`URLError(.timedOut)`, never a `CancellationError`), resent like any network
error; a stall in the answer's body once its status has come leaves the status
standing, and time spent opening or reading your source is not counted.
`FizzyConfig.timeoutInterval` bounds API requests, not this PUT. A
`storageTransport` of your own reports no progress to the SDK, so its PUT is
timed from the handover (or its last read of a streamed body) to its answer,
and abandoned (its call cancelled) at two minutes. On Linux the SDK's own
storage session is timed that way too, since swift-corelibs-foundation tells
the session's delegate, not the task's, when the answer comes and the task
ends: each read of a streamed body re-arms the two minutes, an in-memory
`.data` body (sent with its length, not as a stream, which corelibs would send
chunked) reports no progress to the SDK, so it is bounded by URLSession's own idle
timer alone (`timeoutInterval`, two minutes, re-armed by the task's activity),
never a cap from the handover, there is no separate 40-second connect bound, and a stall in the answer's body after its status fails the attempt
rather than leaving the status standing. On every platform URLSession's
`timeoutIntervalForResource` stays a whole-task cap, set to seven days, since
URLSession can't turn it off. Its URL is a
signed credential until the server's direct-upload expiry; no error renders
more of it than its origin, and errors carry fixed text, not the storage
service's or the transport's. A failed PUT leaves an unattached blob, which
Active Storage purges.

For a background `URLSession`, `prepareUpload` makes the create and returns a
`PreparedUpload` with the PUT unsent (`urlRequest` for
`uploadTask(with:fromFile:)`); `decode(response:request:)` reads the finished
task's answer, and `sendPreparedUpload` sends it in process instead, under the
composite's rules. It holds the signed URL: store a serialized one as a
credential, and prepare again once the storage service refuses it as expired.
The no-redirect rule holds only for the SDK's own sends and for a foreground
session that answers its delegate with
`DirectUploadRedirects.request(_:redirectedFrom:)`. A background session
follows redirects without asking: `decode` rejects a redirected answer, but
only after the bytes have gone. The storage service checks the bytes against
the checksum prepared (`Content-MD5` on S3, the Disk service's signed token)
and rejects a changed file. The blob's `signedId` exists before the PUT: don't
change the file until the send has finished, and don't send a prepared upload
again once it has succeeded.

## Request executor

To own how requests are sent (your own auth, retry, cache, a shared
`URLSession`), give the client a `RequestExecutor`:

```swift
struct AppExecutor: RequestExecutor {
    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        // request.method, .url, .headers (the complete set), .body,
        // .idempotent, .retryPolicy, .operation, .requestOptions
        ...
    }
}

let client = try FizzyClient(executor: AppExecutor(), userAgent: "my-app/1.0")
```

- Each request, each page of a walk included, is exactly one `execute`. The
  SDK does no auth, retry, ETag caching or redirect handling around it, and
  request hooks fire once per `execute`. `retryPolicy` is advice: an
  executor that retries should retry only `idempotent` requests, and a
  follow-up page carries one attempt. A create carrying an
  `Idempotency-Key` is `idempotent` when it is built while the API origin
  honours keys; resend it only with the same key. The SDK sends no support
  probe on this path. Read-your-writes tokens ride in the headers both ways:
  send `Fresh-After` and `Cache-Control` as given, return `Fresh-After` and
  `Freshness` unchanged, and never store a 2xx marked `Freshness: stale`.
- `ExecutorRequest.headers` is the whole set to send: set each one, don't
  append to headers your HTTP stack adds itself. They carry no
  `Authorization`; the executor adds its own.
- Return every final response, whatever its status (200 to 599; anything
  else is `FizzyError.usage`). The SDK maps a non-2xx status to its error as
  it does for its own stack, and a 504 to a request carrying
  `Cache-Control: only-if-cached` to `FizzyError.cacheMiss`.
- Errors you throw reach the caller unchanged, the same instance. Three are
  read: `ExecutorError.cacheMiss` becomes `FizzyError.cacheMiss` (never
  retried, exit code 11), `ExecutorError.timedOut` becomes a retryable
  `FizzyError.network`, and cancellation (`CancellationError`,
  `URLError.cancelled`) becomes `CancellationError`.
- A walk's next link or a page read's continuation that names a user or
  password is refused as `FizzyError.usage` (naming its origin only) before
  your executor or any hook sees it, as on a client with no executor.
- `RequestOptions.configure` is refused (there is no `URLRequest`); its
  `headers` and values reach the executor on the request. A client on an
  executor refuses `enableCache` at construction: the ETag cache belongs to
  the default stack.
- **Say when you revalidated.** When your cache sent validators, the origin
  answered that request 304, and you return the stored 200, pass
  `notModified: true` to `ExecutorResponse`. `observe` and `observePages`
  count it as the ETag cache's 304, so a network emission can say its bodies
  are what your cache held and the app can skip a redraw, and `onRequestEnd` reports
  it as `fromCache`. It is read only on a GET answered 2xx (a returned 304
  is still an `api` error). Leaving it false costs only that redraw; setting
  it wrongly hides a change, so never set it for an answer your cache served
  without asking the origin.
- **A URLCache hides the 304.** A session with a `URLCache` (`URLSession.shared`
  has one) revalidates on its own and hands you its stored 200 in place of the
  origin's 304, so the response alone can't tell you. Either take SDK traffic
  out of the URLCache and keep your own cache:

  ```swift
  let uncached: URLSession = {
      let configuration = URLSessionConfiguration.default
      configuration.urlCache = nil
      configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
      return URLSession(configuration: configuration)
  }()
  ```

  or let the URLCache be your cache and read its revalidations from the task's
  metrics: the load was revalidated when its last transaction went to the
  network and the origin answered it 304.

  ```swift
  final class RevalidationProbe: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
      private let lock = NSLock()
      private var _revalidated = false
      var revalidated: Bool { lock.withLock { _revalidated } }

      func urlSession(_ session: URLSession, task: URLSessionTask,
                      didFinishCollecting metrics: URLSessionTaskMetrics) {
          let last = metrics.transactionMetrics.last
          let revalidated = last?.resourceFetchType == .networkLoad
              && (last?.response as? HTTPURLResponse)?.statusCode == 304
          lock.withLock { _revalidated = revalidated }
      }
  }

  // In execute(_:):
  let probe = RevalidationProbe()
  let (data, response) = try await session.data(for: urlRequest, delegate: probe)
  let http = response as! HTTPURLResponse
  return ExecutorResponse(
      status: http.statusCode, headers: http.allHeaderFields as? [String: String] ?? [:],
      body: data, url: http.url, notModified: http.statusCode == 200 && probe.revalidated)
  ```

  An answer the URLCache served without asking the origin has no network
  transaction, and a fresh 200 has no 304, so neither is flagged. Missing a
  revalidation costs only a redraw.
- `DefaultExecutor` is the SDK's own stack (auth, retry, ETag cache) as an
  executor, to wrap rather than replace:

  ```swift
  let inner = DefaultExecutor(accessToken: token, userAgent: "my-app/1.0")
  let client = try FizzyClient(executor: Logging(inner), userAgent: "my-app/1.0")
  ```

  It authenticates only requests on its `FizzyConfig.baseURL` origin: a
  request a wrapper points anywhere else is `FizzyError.usage` before a
  credential is fetched or anything is sent. Loopback (localhost, 127.0.0.1,
  ::1) is the exception, on any port, so the conformance suite below can run
  against an executor configured for the real API; a `developmentHTTPHosts`
  host gets no such waiver, only the HTTPS exemption on the base origin. A
  loopback request's redirect may stay only on that same loopback origin; a
  redirect to another port, or from the API origin to loopback, is still
  refused. A same-origin redirect of a read its `URLSessionTransport` follows
  is rebuilt per hop as on a client with no executor, with the request's whole
  header set and then `configure`; a write's redirect comes back as the
  response, unfollowed. Its ETag cache, like
  a client's, keys each entry by the URL and every credential the SDK sees on
  the request when it builds it (`Authorization`, `Cookie` and any other header
  the client's auth strategy set, each by name and value; a credential a layer
  below the SDK adds is outside the key), so one executor reused
  across tokens never sends one identity's validator for another or answers
  it with another's body. The cache steps aside for a request whose headers
  carry `Authorization`, `Cookie`, `If-None-Match` or `If-Modified-Since`:
  another identity or the caller's own revalidation, which an entry keyed by
  the auth strategy's credential must not answer. A cache-only read the
  origin answers with a 504 comes back from it as that response (status,
  headers, body, final URL), never retried; a client maps it to
  `FizzyError.cacheMiss`. Its responses carry `notModified` when its ETag
  cache answered a 304 (never for a redirected 304, which the cache does not
  answer, nor a cache-only answer), so a wrapper that returns them unchanged
  reports the revalidation; one that builds its own response sets the flag
  itself.

- `MagicLinkFlow(userAgent:executor:)` sends the sign-in through an
  executor too. Signing in comes before authentication, so each of its
  requests is marked `ExecutorRequest.skipAuth`, and the flow's own cookie
  in its `Cookie` header is its only credential: none on `start`, exactly
  `pending_authentication_token` on `redeem` (a resumed flow's too), the
  session's on `completeSignup`. A wrapped `DefaultExecutor` runs no auth
  strategy for such a request, on any attempt or redirect hop, and keeps its
  cookie store and ETag cache out of it; an app executor that authenticates
  should honour the flag the same way and send no credential of its own.
  Every generated operation called normally has `skipAuth` false.

### Checking an executor

The `FizzyExecutorConformance` library runs the contract against your
executor over a loopback server on 127.0.0.1, with no test framework:

```swift
import FizzyExecutorConformance

let report = await ExecutorConformance.run(AppExecutor())
#expect(report.passed, "\(report)")
```

Its cases: sends-as-given, statuses-pass-through, non-idempotent-once,
write-redirect-not-followed, cache-miss, revalidation, error-keeps-stored,
redirected-read-whole, streaming-body, cancellation, read-your-writes and
errors-pass-through.
No case has a time limit but cancellation's own, so a read-retry policy of
your own (resending an idempotent read's 5xx after a backoff) only makes the
run slower; it changes no verdict.

- write-redirect-not-followed sends a PUT answered 302 and a POST answered
  307, both pointing on the same origin, then a board update through a
  client answered 302. The executor must return the 3xx with its
  `X-Request-Id` (or throw the SDK's `api` error carrying its status and
  request id) and send nothing to the Location. A URLSession
  delegate that follows same-origin redirects follows writes too unless it
  checks the method: return `nil` from `willPerformHTTPRedirection` unless
  `task.originalRequest?.httpMethod` is GET or HEAD.
- error-keeps-stored reads a board under `.networkOnly`, then under
  `.cacheOnly`, then answers the same read 503 and then 500. Each 5xx must
  surface as `api` and leave the stored copy alone: an executor whose
  cache-only read hit before the 5xx must hit after it, with the bytes the
  server sent. One that stores nothing must miss before and after.
- redirected-read-whole executes a board read three times, answered with a
  same-origin 302 that is fresh for an hour, has no body, and points at a
  URL with a query. Each answer must be that 302 or the target's 200 with
  the target's body. An executor that keeps a redirect's empty body as a 2xx
  under the read's URL fails it.

Revalidation reads one board twice through a client
(an executor that sends `If-None-Match` must answer the 304 from its own
stored 200, since a raw 304 reaches the caller as an `api` error), then
executes a second board twice directly: a response carrying `notModified`
fails unless that execute sent the board's ETag and got the 304, and
returned the stored 200. Then it reads a third board plainly, under
`.cacheOnly` and under `.networkOnly`: a flag fails unless the server's
actual reply to that execute's last request was a 304 and the stored 200 came
back, so an answer from the executor's own cache, or one to an
`only-if-cached` the server answered 504, is never a revalidation. Last it
reads a fourth board plainly, changes it, and reads it under `.networkOnly`:
the server answers 200 with the new body whatever validator the read
carried, so a flag there fails. The flag is never required.
