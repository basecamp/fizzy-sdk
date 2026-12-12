# Fizzy SDK

Official multi-language SDK for the [Fizzy](https://fizzy.do) API.

## Languages

### Go

```go
import "github.com/basecamp/fizzy-sdk/go/pkg/fizzy"

client := fizzy.NewClient(cfg, &fizzy.StaticTokenProvider{Token: token})
account := client.ForAccount("12345")

boards, _, err := account.Boards().List(ctx, "")

// One page at a time: persist page.Next and pass it back to resume.
page, err := account.Boards().ListPage(ctx, "", "")
for err == nil && page.HasNext() {
	page, err = account.Boards().ListPage(ctx, "", page.Next)
}
```

### TypeScript

```typescript
import { createFizzyClient } from "@37signals/fizzy";

const client = createFizzyClient({ accessToken: "tok_..." });
const account = client.forAccount("12345");

const boards = await account.boards.list();

// One page at a time: page.next is a plain string to persist and pass back.
const page = await account.boards.listPage();
const more = page.next ? await account.boards.listPage({ continuation: page.next }) : null;
```

### Ruby

```ruby
require "fizzy"

client = Fizzy.client(access_token: "tok_...")

boards = client.boards.list(account_id: "12345")
```

One page at a time (`Fizzy::Page`; an empty `continuation:` reads the first page):

```ruby
page = client.boards.list_page(account_id: "12345")
page.each { |board| puts board["name"] }
later = client.boards.list_page(account_id: "12345", continuation: page.next) if page.has_next?
```

### Swift

```swift
import Fizzy

let client = FizzyClient(accessToken: "tok_...", userAgent: "MyApp/1.0")

let boards = try await client.boards.list(accountId: "12345")

// One page at a time: `next` is a plain String? to persist and pass back
// (nil or "" reads the first page).
let page = try await client.boards.listPage(accountId: "12345")
if let next = page.next {
    let more = try await client.boards.listPage(accountId: "12345", continuation: next)
}
```

### Kotlin

```kotlin
import com.basecamp.fizzy.FizzyClient
import com.basecamp.fizzy.generated.boards

val client = FizzyClient {
    accessToken("tok_...")
}
val account = client.forAccount("12345")

val boards = account.boards.list()
```

Depend on `com.basecamp:fizzy-sdk-cio` (GitHub Packages), which is the SDK plus Ktor's CIO
engine. An app with its own Ktor engine depends on `com.basecamp:fizzy-sdk` alone; see
[Kotlin HTTP engine](#kotlin-http-engine). Maven reads no Gradle module metadata, so it names
the JVM variants, `fizzy-sdk-cio-jvm` or `fizzy-sdk-jvm`.

One page at a time (`Page<T>`; a null or empty `continuation` reads the first page):

```kotlin
val page = account.boards.listPage()
page.forEach { println(it.name) }
val later = page.next?.let { account.boards.listPage(continuation = it) }
```

#### Kotlin HTTP engine

`fizzy-sdk` depends on the Ktor client API and bundles no engine, so it never puts a second
HTTP stack beside your app's. The engine comes from one of these:

| You have | Depend on | Build the client with |
|---|---|---|
| A JVM app with no Ktor engine | `fizzy-sdk-cio` | nothing extra: Ktor finds CIO on the classpath |
| An Android app on OkHttp | `fizzy-sdk` and `io.ktor:ktor-client-okhttp` | `engine = OkHttp.create()` (see below before passing `preconfigured`) |
| A configured Ktor `HttpClient` | `fizzy-sdk` | `httpClient = yourClient` (the SDK doesn't close it) |
| A request executor | `fizzy-sdk` | `executor = ...`: the executor sends every request, and no engine is needed |

With no `engine`, `httpClient` or `executor` set, the SDK takes the engine Ktor's own
lookup picks from the classpath: the highest-priority one, with classpath order breaking
ties. With none there, building the client fails at once with an
`IllegalStateException` that says what to add; so does a `DefaultExecutor` or a
`MagicLinkFlow` built without an engine. With more than one engine on the classpath, set
`engine` to say which.

Prefer an engine of the SDK's own, `OkHttp.create()`, over `OkHttp.create { preconfigured =
appClient }`. A `preconfigured` client brings its interceptors, `Authenticator` and
`CookieJar` along, and they act on every request the SDK sends: an interceptor that adds
your app's credential to every request adds it to the SDK's too, and an authenticator can
answer a Fizzy 401 with it. The engine also shares that client's dispatcher and connection
pool, so closing the engine shuts down the dispatcher your app's client still uses.

An engine or `httpClient` you pass stays yours: `client.close()` leaves it open, so close
it yourself once you are done with the client.

The JVM artifact is Java 17 bytecode.

**Dependency versions.** The SDK's POM asks for Ktor 3.6.1 and kotlinx.serialization 1.12.0
as floors: the versions it builds and passes its tests against in CI. Gradle resolves each
library to the highest version anything in the build asks for, so an app at or above a
floor keeps its own version. The SDK also depends on `io.ktor:ktor-bom` at the floor as a
platform, which gives every Ktor module in your build, your engine included, that floor.
It is a floor, not an alignment: when you upgrade Ktor past it, declare
`implementation(platform("io.ktor:ktor-bom:<your version>"))` yourself so every module moves
together. Maven doesn't read Gradle's platform metadata, so a Maven build aligns Ktor by
importing `io.ktor:ktor-bom` in its own `<dependencyManagement>`.

### Rust

```rust
use fizzy_sdk::{Client, Config, StaticTokenProvider};

let client = Client::new(Config::default(), StaticTokenProvider::new("tok_..."))?;
let account = client.for_account("12345")?;

let boards = account.boards().list().await?;
```

`cargo add fizzy-sdk tokio --features tokio/macros,tokio/rt-multi-thread` — the client is async on Tokio, so the snippet runs inside a `#[tokio::main]` function; `rustls` TLS, MSRV 1.88. On
[crates.io](https://crates.io/crates/fizzy-sdk) and [docs.rs](https://docs.rs/fizzy-sdk);
the [crate README](rust/fizzy-sdk/README.md) covers auth, pagination, errors, hooks and the
develop loop.

## Plain HTTP for a development host

Every client sends only over HTTPS, except to this machine (`localhost`, `127.0.0.1`,
`::1`). A phone on the LAN, or a CLI or MCP server talking to a Fizzy on another box,
reaches a development or self-hosted Fizzy by a LAN name over plain HTTP instead. Name
those exact hosts as development hosts, behind your application's own development flag:
it must be false in release builds, which keep the default HTTPS origin and no HTTP
exception. The option is read from code alone, never from the environment or a config
file.

```go
func newFizzyClient(tokens fizzy.TokenProvider, debugBuild bool) *fizzy.Client {
	cfg := fizzy.DefaultConfig()
	var opts []fizzy.ClientOption
	if debugBuild {
		cfg.BaseURL = "http://fizzy.10.0.1.1.nip.io:3006"
		opts = append(opts, fizzy.WithDevelopmentHTTPHosts("fizzy.10.0.1.1.nip.io"))
	}
	return fizzy.NewClient(cfg, tokens, opts...)
}
```

```typescript
const client = createFizzyClient(
  development
    ? { accessToken, baseUrl: "http://fizzy.10.0.1.1.nip.io:3006", developmentHttpHosts: ["fizzy.10.0.1.1.nip.io"] }
    : { accessToken },
);
```

```ruby
def fizzy_client(token, development: false)
  if development
    Fizzy.client(access_token: token, base_url: "http://fizzy.10.0.1.1.nip.io:3006",
      development_http_hosts: [ "fizzy.10.0.1.1.nip.io" ])
  else
    Fizzy.client(access_token: token)
  end
end
```

```kotlin
val client = FizzyClient {
    accessToken(token)
    if (BuildConfig.DEBUG) {
        baseUrl = "http://fizzy.10.0.1.1.nip.io:3006"
        developmentHttpHosts = setOf("fizzy.10.0.1.1.nip.io")
    }
}
```

Swift and Rust: see [the Swift README](swift/README.md#plain-http-for-a-development-host)
and [the crate README](rust/fizzy-sdk/README.md#local-development-over-plain-http).

Each entry is a bare host (no scheme, port, path, userinfo or wildcard), matched exactly
and case-insensitively, on any port: listing `fizzy.test` does not admit
`storage.fizzy.test`. A malformed entry fails construction. It exempts those hosts from
HTTPS only, never from a same-origin check: a pagination link, continuation or redirect to
another host, listed or not, is still refused, and credentials go only to the base URL's
origin. Every SDK's magic-link flow takes the same list, so a CLI can sign in to that Fizzy.
See [SECURITY.md](SECURITY.md#development-hosts).

## Features

| Feature | Go | TS | Ruby | Swift | Kotlin | Rust |
|---------|----|----|------|-------|--------|------|
| Bearer token auth | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Cookie session auth | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Magic link flow | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Retry + backoff | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Pagination | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| ETag caching | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Webhook verification | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Observability hooks | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Structured errors | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Circuit breaker | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Per-call request options | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Request executor | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Cache policy | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| URL resolution | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |

## Single-page reads

Every list operation the spec marks `Link`-paginated (`x-fizzy-pagination` style
`link`, fourteen today) has a way to read every page: the list method walks them in
TypeScript, Ruby, Swift and Kotlin, while Go's list method reads one page and
`GetAll` / `FollowPagination` walk, and Rust's `list()` returns the first `Page`
for `next_page`, `pages` or `items` to walk on. Each also has a **page sibling** that
reads exactly one page and hands back a continuation for the next: the seam a
stale-while-revalidate cache, an infinite-scroll view or an agent reading until it has
enough needs. The sibling is named after the walking method with `Page` appended in
each language's idiom (`listPage`, `list_page`, `ListPage`, `listClosedPage`, ...),
and a generator refuses a sibling name that collides with another method of the same
service.

```
RECORD Page<T>
  items       : List<T>    -- this page's items, decoded as the walk decodes them
  next        : String?    -- the continuation for the page after this one; null on the last page
  total_count : Integer?   -- X-Total-Count as a non-negative decimal integer; null when absent
                           -- or anything else (Fizzy sends none today)
  has_next    : Boolean    -- next != null
END
```

**The continuation** is the absolute URL of the next page: the `rel="next"` target of
the response's `Link` header, resolved against the URL the response answered. It is a
plain string, so a caller persists it as is and passes the same string back later. It
is opaque: its form may change, and nothing but the page sibling of the operation that
produced it should read it.

```
FUNCTION readPage(operation, params, continuation?) -> Page<T>
  1. If continuation is null or empty: request <- the first request the walking
     method builds from params (path parameters and filters). A query parameter
     the walk requires and params leave out -> usage error, before any request.
  2. Otherwise:
       a. If continuation does not parse as an absolute URL (scheme and host)
          -> usage error.
       b. If its origin is not the configured base URL's origin -> usage error.
       c. If its path is not the path of the request step 1 would build from
          params (its query aside) -> usage error.
       d. request <- GET continuation, verbatim. Query parameters in params,
          required ones included, are ignored and need not be given: the
          continuation carries the query of the read it continues.
     All three checks run before any request is sent.
  3. Send request through the operation's ordinary path: the same auth, headers,
     hooks (the operation info names the walking operation), retry policy and
     error mapping. Exactly one request, plus the retries a GET already gets.
  4. items <- the response's array.
  5. If the response has a Link rel="next": next <- that target resolved against
     the response URL; if next's origin differs from the request's, fail as the
     walk fails for a cross-origin Link. Otherwise next <- null.
  6. total_count <- X-Total-Count if it is a non-negative decimal integer, else null.
END
```

- **No item cap.** A page sibling takes no `maxItems`: trimming a page and then
  handing out its continuation would skip the trimmed items for good.
- **Both ends are checked.** The continuation is server-written when produced and
  caller-held when followed, and a persisted one is input whoever can write the
  caller's storage controls. Step 5 refuses a `Link` off the request's origin, and
  step 2 refuses a continuation off the configured base URL's origin, so credentials
  are never sent anywhere the client was not configured to send them.
- **A continuation is scoped to its call's path.** Step 2c compares the
  continuation's path with the path this call's own path parameters build, the
  account's included, so one saved from one column's cards and passed with another
  column's parameters, to another operation, or under another account is refused
  rather than read as if it answered this call. The comparison is exact, on each
  URL's path as its parser reports it, percent-encoding kept. The path is all an SDK
  can see: two people on one account share every path, so a caller that persists
  continuations keys them by identity, operation and path parameters, as it keys the
  pages themselves. Known limitation: a page that answered from another path, after a
  redirect or a request options `configure` that moved the path, hands out a continuation on that path, which the original parameters then
  refuse, so such an endpoint can be read past its first page only by its walk.
  Fizzy does not redirect API reads. Walks are unaffected: they follow their own next
  links through step 5, never step 2.
- **Path parameters stay required.** A page sibling takes its walk's path parameters
  either way, since step 2c needs them. Its walk's required query parameters (`q` on
  the search sibling) are optional in the sibling's signature: needed for the first
  page, ignored with a continuation.
- **Hooks.** A page read fires the operation and request hooks, named as the walking
  operation, but never the per-page pagination hook (Ruby's `on_paginate` and its
  equivalents), whether it reads the first page or follows a continuation.
- **One code path.** The walk reads its first page with the sibling's request and
  follows `Link` with the same resolution and the same origin check, against the
  origin the request was sent to (the configured base URL's), never a URL a redirect
  answered from, so the two cannot disagree about what the next page is.

The `page-read` cases in `conformance/tests/pagination.json` hold every SDK to this.
The same contract, with the same names, is in basecamp-sdk's SPEC.md §8
"Single-Page Reads". One name differs: basecamp-sdk's Rust calls the
record `PageRead<T>`, because its `Page<T>` is the walk's cursor. Fizzy's Rust
`Page<T>` already was a single page, so it gains `next()` and the `*_page` siblings
rather than a second type.

## Resolving Fizzy URLs

Every SDK reads a Fizzy URL from outside the program (a pasted card link, a
notification's target) and says which read it addresses: the kind, the generated
operation and its ids, and a `#comment_<id>` anchor, or that it is another
account's, not one this SDK reads, not this Fizzy, or not a URL. It never
guesses from a path's shape and sends nothing. A client on hosted Fizzy accepts
both `https://app.fizzy.do` and `https://fizzy.do`; pass any other origin
(`http://fizzy.localhost:3006`, a staging host) as `origins`. The contract,
with what it leaves out, is [`spec/url-resolution.md`](spec/url-resolution.md).

```go
got, _ := account.ResolveURL(link)
if got.Outcome == fizzy.ResolvedResource && got.Resource.Kind == fizzy.ResourceKindCard {
	number, _ := got.Resource.Param("cardNumber")
	card, _, err := account.Cards().Get(ctx, number)
}
```

```ts
const r = account.resolveUrl(link);
if (r.outcome === "resource" && r.kind === "Card") {
  const [{ value: cardNumber }] = r.params;
  const card = await account.cards.get(cardNumber);
  if (r.anchor) await account.comments.get(cardNumber, r.anchor);
}
```

```ruby
resolved = client.resolve_url(link, account_id: "1234567")
if resolved.resource? && resolved.resource.kind == :card
  card = client.cards.get(account_id: resolved.account_id, **resolved.resource.params)
end
```

```kotlin
val r = account.resolveUrl(link)
if (r is ResolvedUrl.Resource && r.kind == ResourceKind.Card) {
    val card = account.cards.get(r.integer("cardNumber")!!)
}
```

```swift
let account = client.forAccount("1234567")
if case .resource(let ref) = try account.resolveURL(link), ref.kind == .card, let n = ref.int("cardNumber") {
    let card = try await account.cards.get(accountId: ref.accountId, cardNumber: n)
}
```

```rust
if let ResolvedUrl::Resource(found) = account.resolve_url(link, &[])? {
    if found.kind == ResourceKind::Card {
        if let Some(number) = found.param("cardNumber").and_then(|v| v.as_i64()) {
            let card = account.cards().get(number).await?;
        }
    }
}
```

## Service test doubles (Swift, Kotlin)

The two mobile SDKs generate a fakeable surface beside every service, so app
code can depend on it and a unit test can hand it a small fake instead of HTTP
(basecamp-sdk SPEC §18 "Service Test Doubles").

**Swift.** Every service class conforms to `<Name>ServiceProtocol`
(`BoardsServiceProtocol`, `CardsServiceProtocol`, ...). Code that should be
testable depends on the protocol and is handed the real service, `client.boards`,
in production. A fake conforms to the protocol and to `FizzyFake`, and
implements only the methods its test calls; every other method, including any
the SDK adds in a later release, throws `NotFakedError`:

```swift
struct BoardHeader {
    let boards: any BoardsServiceProtocol   // client.boards in the app

    func title(accountId: String, boardId: String) async throws -> String {
        try await boards.get(accountId: accountId, boardId: boardId).name
    }
}

struct FakeBoards: BoardsServiceProtocol, FizzyFake {
    let board: Board
    func get(accountId: String, boardId: String, requestOptions _: RequestOptions) async throws -> Board { board }
}
```

Each requirement is the method's full signature, ending in
`requestOptions: RequestOptions` (see [Request options](#request-options)), so a
fake implements `get(accountId:boardId:requestOptions:)`. Protocol requirements
cannot carry default arguments, so conveniences on the protocol supply them:
`boards.get(accountId:boardId:)`, `boards.list(accountId:)`,
`boards.listPage(accountId:continuation:)` work on `any BoardsServiceProtocol`
as they do on the class. A fake that implements only the shorter form still
compiles, since it merely shadows the convenience, but a caller holding the
protocol type reaches the requirement, and the `NotFakedError` names it and the
missing `requestOptions _: RequestOptions`. The protocols refine `Sendable`, so a
fake that records calls is an `actor`. The service classes do not conform to
`FizzyFake`, so the compiler holds each to every requirement.

**Kotlin.** Every service class implements `<Name>Api` (`BoardsApi`, `CardsApi`,
...). Every member has a body that throws `NotImplementedError`, so a fake
overrides only what its test calls:

```kotlin
class BoardHeader(private val boards: BoardsApi) {   // account.boards in the app
    suspend fun title(boardId: String): String = boards.get(boardId).name
}

val fake = object : BoardsApi {
    override suspend fun get(boardId: String, requestOptions: RequestOptions) = board
}
```

The interface declares the default arguments, `requestOptions`'s among them, and
an override inherits them, so callers still write `boards.get(id)` while a fake
overrides the full signature: an `override` without `requestOptions` matches no
member and does not compile.

**Both.** Page siblings ([Single-page reads](#single-page-reads)) are on the
surface too, so a fake can answer `listPage` and a caller can walk pages by hand
through the protocol or interface type. The accessors (`client.boards` in Swift,
`account.boards` in Kotlin) keep returning the concrete classes, so existing
call sites compile unchanged and the class is what a protocol-typed parameter
receives in production.

## Request options

An app that brings its own transport often needs to tell it something about one
call: a cache policy its repository layer chose, a tracing tag, an idempotency key it
minted. The SDK can't know what those mean, so it doesn't try. **Request options**
carry them. The caller attaches values to a call. The SDK passes them to the transport
on every request the call makes, without reading them. Nothing reaches the wire unless
the caller asked for a header.

```
RECORD RequestOptions
  values    : TypedMap            -- caller-defined keys; the SDK never reads, logs or sends them
  headers   : Map<String, String> -- extra headers, sent on every request the call makes
  configure : (NativeRequest) -> void?  -- mutates the native request just before it is sent
  signal    : AbortSignal?        -- TypeScript only
END
```

The empty default changes nothing: a call made with it sends exactly what it sent
before.

- **Every operation takes them**, including walks and page siblings (`listPage`, ...),
  in the language's idiom (table below). The options are threaded through the shared
  request and pagination paths, not per method.
- **They reach every request a call makes:** every retry attempt, the replay after a
  401 token refresh where the SDK replays one, every page a walk
  fetches, and both reads of a page sibling and the continuation it hands out (each one
  its own call). Options never outlive the call.
- **Owned headers are refused.** `Authorization`, `Cookie`, `User-Agent`, `Accept` and
  `Content-Type` belong to the SDK. `Cookie` is Fizzy's addition to basecamp-sdk's list,
  because `CookieAuth` carries the session in it. A caller header naming one of them, in
  any case, is a `usage` error raised before anything is sent. So is a transport header
  (`Host`, `Content-Length`, `Transfer-Encoding`, `Connection`, `Keep-Alive`,
  `Upgrade`, `Expect`, `TE`, `Trailer`), a name that isn't an RFC 9110 token, a value
  carrying CR, LF or NUL, and two names that differ only by case. An SDK whose HTTP stack
  refuses more refuses those too.
- **The ETag cache steps aside.** A call carrying caller headers is sent as given: the
  cache adds no `If-None-Match` of its own and answers no 304 from its store.
- **`configure` is the escape hatch.** It runs last on every attempt and page, after the
  SDK's own changes, so it can change anything but the origin and the method. A
  `configure` that changes either is refused with `usage`, and the request isn't sent.
  Go has none: the `http.RoundTripper` you give the client already is one.
- **Never across an origin.** Caller headers and `configure` apply only to requests to
  the API origin. A request the SDK is asked to send off that origin (an absolute URL, a
  per-call `baseUrl`, a next link or redirect elsewhere) is refused with `usage` before
  anything is sent, options or not. What your own transport or middleware does with a
  request after the SDK hands it over is yours.
- **The caller's header wins over an auth strategy's.** A custom auth strategy that sets
  a header the SDK doesn't own is overridden by a caller header of the same name, on
  every attempt.

| SDK | Argument | Values | What the transport receives |
|-----|----------|--------|-----------------------------|
| Go | none: `ctx`. `fizzy.WithRequestOptions(ctx, fizzy.RequestOptions{Header: h})` | `context.WithValue` | `req.Context()` in your `http.RoundTripper`; `fizzy.RequestOptionsFromContext` |
| TypeScript | trailing `requestOptions?: RequestOptions` | `values` keyed by your symbol or string; `signal` | `requestOptionsFor(request)` inside the `fetch` client option |
| Ruby | `request_options:` keyword (`Fizzy::RequestOptions.new(values:, headers:, configure:)`) | `values` hash | `env.request.context[Fizzy::RequestOptions::CONTEXT_KEY]` in middleware installed with `Fizzy::Client.new(faraday: ->(conn) { ... })` |
| Swift | `requestOptions: RequestOptions = .init()` | your `RequestOptionKey` types, `.with(Key.self, value)` | `Transport.data(for:requestOptions:)`, defaulting to `data(for:)` |
| Kotlin | `requestOptions: RequestOptions = RequestOptions.Default` | Ktor `AttributeKey<T>`, `RequestOptions.with(key, value)` | each value in `HttpRequestBuilder.attributes` (the whole set under `RequestOptions.Key`), for any Ktor plugin on your `HttpClient` |
| Rust | none: a scope. `account.with_request_options(...)` and `client.with_request_options(...)` return a client whose every call carries them | `http::Extensions` via `.value(v)`, keyed by type | `HttpClient::send_with_options(request, &options)`, defaulting to `send` |

The conformance cases are in `conformance/tests/request_options.json`. The mock server
sees only the wire, and a value never reaches it. So each runner installs a probe at its
transport seam that reflects a value it passed into an `X-Conformance-Probe` header.
That header is what proves the value reached the transport on each request.

The same contract, with the same names, is in basecamp-sdk's SPEC.md §13 "Per-Call
Request Options". Fizzy's one difference is that `Cookie` is owned.

### Cache policy

One value under `values` is the SDK's own: the **cache policy**, how a read uses what
is stored, one request wide. Each value means what the matching HTTP request directive
means (RFC 9111 §5.2.1).

| Policy | Directive | With the ETag cache |
|--------|-----------|---------------------|
| default | (none) | Revalidate: send the stored validator; a 304 is answered from the store. |
| cacheOnly | `only-if-cached` | Answer from the store without sending anything. Nothing stored is `cache_miss`, never retried. |
| networkOnly | `no-cache` | Go to the origin first; a 304 confirms what is stored, and what comes back is stored. |

- **Without the ETag cache**, a GET under cacheOnly or networkOnly carries
  `Cache-Control: only-if-cached` or `no-cache`, set before the caller's headers, so a
  caller `Cache-Control` replaces it. The transport still receives the policy with the
  other values, so an HTTP cache beneath it (URLCache, OkHttp, a service worker, a
  Faraday cache middleware) can act on either. A 504 answering `only-if-cached` is
  `cache_miss`.
- **Under a request executor**, the policy reaches `execute` in the request options and
  the matching `Cache-Control` is set too, so an executor that keys on either sees it.
- **Reads only.** A request that is not a GET ignores the policy, and an executor is
  handed default for it, so a write called with cacheOnly is sent, not refused as a miss.
  A value that is not one of the three is default.
- **The store** keys an entry on the URL and every credential the SDK sets on the request
  (`Authorization`, `Cookie`, any other header the auth strategy sets), each by name and
  value, so a token and a cookie session never share one. A credential added below the
  SDK, by your middleware, transport or executor, is not guaranteed to be in the key: an
  app that carries identity there should leave the store off. Nor does the store keep a redirected answer. It keeps the response's `Link`, `X-Total-Count` and
  final URL, so a walk answered from the store resolves its pages as the network walk
  would. It steps aside for a call carrying caller headers or `configure` (cacheOnly is
  then `cache_miss` without sending anything), and drops an entry on 401, 403, 404 and
  410.

| SDK | Key | Values |
|-----|-----|--------|
| Go | the `RequestOptions.CachePolicy` field | `fizzy.CachePolicyDefault` (the zero value), `CachePolicyCacheOnly`, `CachePolicyNetworkOnly` |
| TypeScript | the exported symbol `CACHE_POLICY`: `{ values: { [CACHE_POLICY]: "cache-only" } }` | `"default"`, `"cache-only"`, `"network-only"` |
| Ruby | `Fizzy::CachePolicy::KEY`: `values: { Fizzy::CachePolicy::KEY => Fizzy::CachePolicy::CACHE_ONLY }` | `:default`, `:cache_only`, `:network_only` |
| Swift | `CachePolicy.Key`: `.init().with(CachePolicy.Key.self, .cacheOnly)` | `.default`, `.cacheOnly`, `.networkOnly` |
| Kotlin | `CachePolicy.Key`: `RequestOptions.with(CachePolicy.Key, CachePolicy.CacheOnly)` | `Default`, `CacheOnly`, `NetworkOnly` |
| Rust | the `fizzy_sdk::CachePolicy` type: `RequestOptions::new().value(CachePolicy::CacheOnly)` | `Default`, `CacheOnly`, `NetworkOnly` |

The conformance cases are in `conformance/tests/cache_policy.json`. The contract is
basecamp-sdk's SPEC.md §13 "Cache Policy and Reactive Reads".

**Reactive reads (Swift, Kotlin, TypeScript).** `observe` reads cached-then-fresh over any
read that passes on the request options it is handed; `observePages` does the same over a
walk of a page sibling.

| SDK | observe | observePages | Stream |
|-----|---------|--------------|--------|
| Swift | `client.observe { options in try await client.boards.get(..., requestOptions: options) }` | `client.observePages { continuation, options in try await client.boards.listPage(..., continuation: continuation, requestOptions: options) }` | `AsyncThrowingStream` |
| Kotlin | `client.observe { options -> ... }` | `client.observePages { continuation, options -> ... }` | cold `Flow` |
| TypeScript | `client.observe((o) => client.boards.get(id, o))` | `client.observePages((continuation, o) => client.boards.listPage({ continuation }, o))` | `AsyncIterable` |

- **Cache pass,** only when the client has the ETag store or an app executor: one
  cacheOnly read. It emits on success and emits nothing on any error, a cache miss
  included. With neither, there is one emission, from the network.
- **Network pass,** always: a networkOnly read, whatever policy the caller set. It
  emits, or ends the stream with its error after any cache emission, which stands.
- **`notModified`** on the network emission is true when every GET of that pass was a
  304 the SDK's store answered, or, under an app executor, came back 2xx with the
  executor's `notModified` flag set (below). The bodies are then what was stored when
  each GET was sent: usually the cache emission's value, but another read can refresh the
  store between the passes. Skip a redraw only if this stream's cache emission was
  rendered and nothing else wrote the store meanwhile; when unsure, render. A 304 can
  still carry a new `Link` or `X-Total-Count`, so take continuations from the network
  pages. A redirected
  304 is never the store's to answer, so it is no revalidation. A pass that sent nothing
  is not `notModified`.
- **`observePages`** emits the stored prefix of the walk (up to the first miss), then the
  whole network walk. Both passes stop at the client's page cap; `complete` is whether
  the last page read had no next link, so reconcile against a walk only when it is
  complete.
- **Cancellation:** cancelling the consuming task (Swift), the collecting coroutine
  (Kotlin), or leaving a `for await` early (TypeScript; or an `AbortSignal` in the
  options) cancels the request in flight.

Go, Ruby and Rust have no `observe`, as in basecamp-sdk.

## Request executor

Request options pass values to the transport. An app that wants to own the HTTP
exchange itself can go further: an offline cache, its own HTTP stack, a request queue,
or recorded responses in tests. The **request executor** is that seam. The SDK still
builds every request: method, URL, owned headers, body, and the operation's name. The
executor sends it and hands back the response. The SDK then maps the response as
always: statuses to errors, pagination, decoding.

```
RECORD ExecutorRequest
  method, url, headers, body   -- what to send, exactly; the headers are the complete set
  operation                    -- the generated operation's name, e.g. "ListBoards"
  idempotent                   -- whether a retry may resend it
  requestOptions               -- the call's options, unread by the SDK
  skipAuth                     -- send without the client's auth strategy (the magic-link flow)
END
RECORD ExecutorResponse
  status, headers, body, url   -- url: where the response came from, after any redirect
  notModified                  -- default false: the executor's cache revalidated a stored 200 with a 304
END
```

- **The default executor is the SDK's own stack** (auth, retry, the redirect and origin
  guards) wrapped as an executor. An app executor can delegate to it for what it doesn't
  handle itself. A client built with an executor refuses `enableCache` and a custom
  transport: caching and the wire are the executor's job (or the default executor's,
  where an SDK's default executor takes a cache). It sends no downloads: `uploads.download`
  under it is a usage error before any request (see [Downloads](#downloads)).
- **What the SDK maps.** A timeout, a cache miss, cancellation, and every HTTP status
  the executor returns become the SDK's usual errors. Anything else the executor throws
  is the app's own error and **passes through unchanged**, not wrapped. Rust, whose
  calls return one error type, hands it back inside a non-retryable `network` error;
  `executor_error()` returns it as the app raised it.
- **Cache miss.** A read sent with `Cache-Control: only-if-cached` that finds nothing
  is `cache_miss` (exit code 11). That is either the executor's own cache-miss error,
  or a 504 answering a request that carried `only-if-cached`. It is never retried.
- **Revalidated responses.** An executor whose cache revalidated a stored response, and
  was answered 304 by the origin for *this* request, returns the stored 200 with
  `notModified` set: Swift `ExecutorResponse(..., notModified: true)`, Kotlin
  `ExecutorResponse(..., notModified = true)`, TypeScript `markNotModified(response)`
  (`isNotModified` reads it), Ruby `Fizzy::ExecutorResponse.new(..., not_modified: true)`,
  Rust `ExecutorResponse::new(...).with_not_modified()`. The SDK reads it only on a GET
  answered 2xx; a 304 returned as the status is still an API error. The request hooks
  report a flagged response as `fromCache`, and `observe` counts it as the store's 304.
  Set wrongly it hides a change, so never set it for an answer the cache served without
  asking the origin. Swift's and Rust's default executors set it when their own ETag
  store answered the 304; Kotlin's, Ruby's and TypeScript's hold no store on their
  execute path and never set it. Go's executor returns an `*http.Response`, which has no
  place for the flag, and Go has no `observe`; as in basecamp-sdk, Go has no flag yet.
- **Construction refusals.** A client given an executor refuses a second transport, and
  a default executor refuses to wrap another executor. Both are usage errors at
  construction.
- **Magic links.** `MagicLinkFlow` takes an executor too. Signing in comes before
  authentication, so the flow's requests carry `skipAuth` (`SkipAuth` in Go, `skip_auth`
  in Ruby and Rust). The default executor sends them without its auth strategy, so the
  flow's own cookies (`pending_authentication_token`, then `session_token`) are the only
  credential on the wire, and every other request keeps the strategy's Authorization and
  Cookie. An app executor that does its own auth must honor `skipAuth`, or run the flow
  through an executor without session auth: otherwise a signed-in session rides along,
  and Fizzy turns a signed-in caller away from sign-in.

| SDK | Use an executor | Executor type | Default executor | Conformance suite |
|-----|-----------------|---------------|------------------|-------------------|
| Go | `fizzy.NewClient(cfg, tp, fizzy.WithExecutor(e))` | `fizzy.Executor` (`fizzy.ExecutorFunc`) | `fizzy.NewDefaultExecutor(cfg, tp)` | `executortest.Run(t, e)` (`go/pkg/fizzy/executortest`) |
| TypeScript | `createFizzyClient({ executor })` | `RequestExecutor` | `defaultExecutor({ accessToken })` | `runExecutorConformance` from `@37signals/fizzy/executor-conformance` |
| Ruby | `Fizzy::Client.new(config:, executor:)` | any object with `call(request)` | `Fizzy::DefaultExecutor` | `Fizzy::ExecutorConformance.run(executor)` |
| Swift | `FizzyClient(..., executor:)` | `RequestExecutor` | `DefaultExecutor` | `ExecutorConformance.run(executor)` (product `FizzyExecutorConformance`) |
| Kotlin | `FizzyClient { executor = ... }` | `fun interface RequestExecutor` | `DefaultExecutor { }` | `com.basecamp.fizzy.testing.ExecutorConformance.check { baseUrl -> executor }` |
| Rust | `Client::builder(config).executor(e).build()` | `RequestExecutor` | `DefaultExecutor` | `fizzy_sdk::executor_conformance::run(executor)` (feature `executor-conformance`) |

**The conformance suite** is shipped in each SDK so an app can check its own executor
against the contract. Its cases: a request is sent as given; statuses pass through;
a non-idempotent request is sent once; cache miss; revalidation; a streaming body;
cancellation; the app's own errors pass through; a write's redirect comes back unfollowed
(`write-redirect-not-followed`); a 503 and a 500 leave a stored copy alone, and a
cache-only hit returns the bytes the server sent (`error-keeps-stored`); a read
answered by a long-lived redirect comes back as that redirect or its target's whole
answer, never the redirect's empty body stored as a 200 (`redirected-read-whole`,
built on a board read where basecamp-sdk's uses a download's first hop, since Fizzy has
no download flow); and `not-modified`. That one checks
only the flags an executor sets: a flag passes only when the suite's server really
answered that request 304 and the stored 200 came back. It also reads a primed resource
under cacheOnly and networkOnly, and a cacheOnly hit must never be flagged. Then it
changes that resource on the server and reads it networkOnly again: the answer is a
fresh 200, so a flag on it fails, even when the request carried the old validator. An executor
that never sets the flag passes. TypeScript runs the policy probes as cases of their own
(`not-modified-cache-only`, `not-modified-network-only`), Kotlin as
`not-modified-cache-only`, Ruby and Rust inside `not-modified`, and Swift inside
`revalidation`. `conformance/tests/executor.json`
holds the shared cache-miss case every runner plays.

**Each case's time budget.** Go, TypeScript, Ruby and Kotlin give each case 60 s by
default, enough for an executor that keeps a retry policy with real backoff (a read's
5xx resent three times at about 1, 2 and 4 s): Go `executortest.CheckWith`/`RunWith`
with `WithCaseTimeout(d)`, TypeScript `caseTimeoutMs`, Ruby `case_timeout:`, Kotlin
`ExecutorConformance.check(caseTimeout) { … }`. Swift and Rust bound no case. Keep the
retry rule and shorten its waits in a conformance run rather than raising the budget.

The same design is in basecamp-sdk's SPEC.md §13 "Request Executor", including
"Revalidated responses" and "Each case's time budget".

## Uploads

Every SDK uploads a file in one call: `uploads.upload` hashes the bytes, creates the
direct upload (`CreateDirectUpload`, the generated operation), then PUTs the bytes to the
storage URL Fizzy answered. It returns an `UploadedFile`: `signedId` sets a card's
image or a user's avatar (`UpdateUser`'s `avatar`), and `richTextTag(caption?)` renders the `<action-text-attachment sgid="…">` that
embeds the file in a description or comment.

```
uploads.upload(source, filename?, contentType?, onProgress?, requestOptions?) -> UploadedFile
RECORD UploadedFile
  signedId, attachableSgid, filename, contentType, byteSize
  richTextTag(caption?)
END
```

- **Sources.** Bytes, a file, or a stream that can be opened again (Go: a `RequestBody`;
  TypeScript: bytes, a `Blob` or a stream factory with its size). A one-shot stream is a
  usage error before any request: a resend must send the same bytes.
- **The storage hop is not an API request.** Fizzy answers a presigned S3 URL (SaaS), or
  a signed Disk-service path on its own origin (self-hosted). The URL authenticates the
  PUT itself, so the PUT carries exactly the headers Fizzy answered with and an exact
  `Content-Length`: no `Authorization`, no cookies, none of the call's request-option
  headers. It doesn't go through a request executor, fires no hooks, uses no ETag cache
  and follows no redirect. Plain `http` is refused unless the base URL policy would
  allow it.
- **Resends are safe.** The create fixes the storage key and the bytes' Content-MD5, so the
  PUT is resent on network errors and 429, 502, 503 and 504 under the client's retry
  settings; the create is not. A source that changes after it was hashed is a usage
  error, and storage refuses different bytes under the same checksum.
- **Bounded wherever no bytes move, never as a whole.** A large file on a slow link still
  goes. Each attempt has 40 seconds to have a connection, one budget for the connect,
  the TLS handshake and a proxy's `CONNECT` (Ruby times 30 to connect and 10 for TLS
  apart; TypeScript's is undici's 10 for connect and TLS together), and two
  minutes in which the transport takes no byte of the file
  or, once the file is sent, the storage service doesn't answer. Any of them lapsing fails
  the attempt as the SDK's retryable network error, naming the phase, never as a
  cancellation; it is resent like any network error, so a storage host that never answers
  costs about two minutes an attempt. Once the answer's status has come, a stall in its
  body leaves the status standing: a 2xx means storage has the file. Two platform
  limits remain, each in its SDK's README: Swift's URLSession keeps a seven-day
  whole-task cap it can't switch off, and on Linux Swift bounds an in-memory body by
  URLSession's own idle timer alone. The API's request
  timeout doesn't apply to the PUT. Where a platform can't bound a phase on its own, its
  SDK's README says how it is bounded instead.
- **The URL is a capability.** It expires after the server's direct-upload lifetime
  (Fizzy's default is 48 hours). No error, log line
  or description renders it past its origin, and the storage service's error body
  (which can echo the signed request) is never read.
- **Errors.** 403: the URL expired, or the request didn't match the size, type or
  checksum it was made for; start a new upload. 404: the URL expired or was never valid. 422: the
  file didn't match the size, type or checksum it was created with.
- **Prepared uploads (Swift, Kotlin).** `prepareUpload` hashes a file and creates the
  upload, returning a `PreparedUpload` an app can hand to a background session;
  `sendPreparedUpload`, or the app's own session or worker, sends it, and
  `decode` turns the answer into the `UploadedFile`. It holds the signed URL: treat it as
  a secret until it expires.

Each SDK's README shows its spelling: [Go](go/README.md#uploads),
[TypeScript](typescript/README.md#uploads), [Ruby](ruby/README.md#uploads),
[Swift](swift/README.md#uploads), [Kotlin](kotlin/README.md#uploads),
[Rust](rust/fizzy-sdk/README.md#uploads).

## Downloads

Every SDK downloads a file Fizzy serves behind an authenticated URL in one call:
`uploads.download` takes a rich-text attachment's `url`, an export's `download_url`, or any
other blob URL on the API, and returns the file as a stream.

```
uploads.download(url) -> DownloadResult
RECORD DownloadResult
  body (a stream; the caller closes it), contentType, contentLength (-1 when unknown), filename
END
```

It is basecamp-sdk's two-hop download (its SPEC §14), on Fizzy's Active Storage URLs.

- **The URL.** A path beginning with a single `/` (a rich-text attachment's `url` is
  relative and names its account: `/123/rails/active_storage/blobs/redirect/…`) is resolved
  against the base URL. An absolute `http` or `https` URL has its origin replaced by the
  base URL's, keeping its path and query. Anything else is a usage error before any
  request. The URL names the account; none is added. `filename` is the last non-empty segment
  of the URL's path, percent-decoded once, or `download` when there is none or it would
  name a directory (empty, `.`, `..`, or holding `/` or `\` once decoded). It is still the
  server's text: make it safe for your file system before writing to it. A user's `avatar_url` is not a download URL:
  an uploaded avatar redirects to a resized variant, which redirects again, and hop 2 follows
  no redirect.
- **Hop 1 is the API.** An authenticated `GET` with the client's credentials and
  `User-Agent` alone: no JSON headers, no request-option headers, no ETag cache, and no
  redirect followed. It is resent on network errors and 429, 502, 503 and 504 under the
  client's retry settings (`Retry-After` honoured); a 500 is not. Under an executor of your
  own it is one execute, and an executor that followed the redirect itself has fetched the
  file. The default executor sends no downloads: under one, or a wrapper that hands it the
  request, a download is a usage error before any request. The API's request timeout bounds it until its answer has come. The request hooks
  see it at its origin alone.
- **What hop 1 answers.** A redirect is hop 2's target. A redirect to Fizzy's sign-in
  (`/session/…` on the API's origin, which is how Fizzy answers a lapsed cookie session)
  is an `auth_required` error, not a file. A `Location` that is missing, doesn't parse,
  carries a username or password, or isn't `https` (plain `http` only where the base URL
  policy would allow it) is an API error that renders none of it. A 2xx is the file
  itself. Any other status is mapped as for any request.
- **Hop 2 is the storage service.** One `GET` to the redirect's target, on the transport
  uploads use, whatever its origin (a presigned S3 URL, or the Disk service on Fizzy's
  own): no credentials, no executor, no hooks, nothing but the `User-Agent`. It is never
  resent and follows no redirect (an API error, "redirect N on the signed download hop is
  not followed"). A non-2xx is "download failed with status N", and its body is not read.
- **Bounded wherever no bytes move, never as a whole.** A large file on a slow link still
  comes. Hop 2 has 40 seconds to connect, and two minutes for the storage service to
  answer or, once it has, for a read of the body to get a byte. Time the caller spends
  between reads isn't counted. A stall is the SDK's retryable network error, naming the
  phase, from the call or from the body's read. Where a platform can't tell connecting
  from waiting (Swift, Kotlin, Rust: the two minutes include the connect) or times the
  connect its own way (TypeScript: undici's 10 seconds; Ruby: 30 to connect and 10 for
  TLS), or can't stream a body (Swift on Linux, a file an executor answered), its SDK's
  README says how it is bounded instead.
- **The target is a capability.** No error, hook or log line renders it past its origin.

Each SDK's README shows its spelling: [Go](go/README.md#downloads),
[TypeScript](typescript/README.md#downloads), [Ruby](ruby/README.md#downloads),
[Swift](swift/README.md#downloads), [Kotlin](kotlin/README.md#downloads),
[Rust](rust/fizzy-sdk/README.md#downloads).

## License

MIT
