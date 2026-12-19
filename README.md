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
| Read-your-writes tokens | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Idempotency keys | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |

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
  What the SDK decided from the call's options stands: a `Cache-Control: only-if-cached`
  set in `configure` doesn't make the read cache-only to the read-your-writes tokens or
  to the `require` mode. Use the cacheOnly policy or a caller header for that.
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
  where an SDK's default executor takes a cache).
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

## Read-your-writes tokens

A client that writes and then reads can be answered by a database replica that hasn't
applied its write yet: the card it just closed reads as open, and an app that redraws
from that read reverts the row. The server fixes this with a token. It mints one after
the write commits and judges it when the client echoes it back. To the client the token
is opaque, like a pagination cursor or an `ETag`: the SDK stores it and sends it back,
and never parses, compares or edits it. Against a server that sends no tokens (Fizzy
today), nothing in this section changes a request.

**The wire.**

| Header | Direction | Value |
|--------|-----------|-------|
| `Fresh-After` | response | One token: 1 to 512 characters of `[A-Za-z0-9._-]`, on a response whose request committed a write. |
| `Fresh-After` | request | The client's live tokens, oldest first, joined by `", "`, at most 4. GET and HEAD only. |
| `Freshness` | response | On a read that carried tokens. `fresh`: the read reflects every write its tokens name. `stale`: it doesn't. Absent, or any other value, means unknown. |

The SDK reads a response's `Fresh-After` only when the whole value matches the token
grammar. Anything else (a list, a parameter, an empty or over-long value) is ignored.
`Freshness` is compared case-sensitively, and any other value counts as unknown. A
request's `Fresh-After` is at most 2,048 bytes. When the live tokens would exceed that,
the SDK leaves off the oldest until they fit.

**The jar.**
- Each client holds one jar, and its account clients share it.
- It holds at most 4 entries of `(token, receivedAt)`, in the order they arrived, where
  `receivedAt` comes from a monotonic clock.
- It lives in memory only and is safe for concurrent calls.

**Capture.** On every response to a request on the API origin, whatever the method and
status, the SDK reads `Fresh-After` before it decodes or maps anything. A 204 and an
error response capture alike. A response from any other origin is neither captured nor
judged, and neither is a cache-only read. A token T answering a request on the API
origin:

1. drops any held entry whose token equals T;
2. adds T with `receivedAt` now;
3. drops the earliest received while more than 4 are held.

A newer token does not replace an older one. A token names only the writes the primary
that minted it had made, so after a failover, or a switch back to a former primary, it
need not cover a write an older token names. The server joins every token a read sends.
Serial writes therefore hold up to 4 tokens for 15 s each, and so do overlapping writes
answered in either order. The rule needs no parsing and no order among tokens.

**Expiry.**
- An entry is live for 15 s after it arrived. An expired entry is dropped and never sent
  on a new call. A retry of a call may resend the tokens the call's first attempt carried,
  one of them now expired; the server ignores an expired token, so that retry is answered
  as one without it would be.
- Nothing drops an entry early but the cap and `clear()`. No `Freshness` answer, whatever
  its value, drops a token: an unknown answer says nothing about the token, and an entry
  the server could not use simply expires.

**Attach.** When the jar holds a live entry, every GET and HEAD the SDK sends on the API
origin carries:
- `Fresh-After` with the live tokens;
- `Cache-Control: no-cache`, unless the SDK already set a `Cache-Control` of its own.
  This keeps a cache beneath (the ETag store, a URLCache, OkHttp, an app executor's)
  from answering from a copy stored before the write.

That covers every page of a walk too. Both headers are set after the SDK's own headers
and before the caller's, so a caller's `Fresh-After` or `Cache-Control` replaces them.
Neither is set:
- on a POST, PUT, PATCH or DELETE;
- on a cache-only read;
- under the `omit` mode (below);
- on any request off the API origin.

The SDK's own `Fresh-After` is not a caller header. It doesn't make the ETag cache step
aside, and it isn't part of the cache key.

**The store rule.** A 2xx carrying `Freshness: stale` is returned to the caller but never
stored, and the entry already held stays. A 304 carrying `Freshness: stale` still
answers from the entry it validated, and stores nothing back.

**Through a request executor.** The jar sits above the executor. Tokens go out in the
executor request's headers and come back in its response's headers. An app executor
must:
- send `Fresh-After` and `Cache-Control` as given;
- return `Fresh-After` and `Freshness` unchanged;
- if it keeps a store, never store a 2xx carrying `Freshness: stale`. The server marks
  that answer `Cache-Control: private, no-store`, so a store that honours `no-store`
  already complies.

The executor conformance case `read-your-writes` checks this.

**Freshness mode** is a per-call request option the SDK reads:

| Mode | Meaning |
|------|---------|
| automatic | The default. Tokens are attached, and `Freshness` changes nothing about the call. |
| require | Tokens are attached. A GET or HEAD that maps to success fails unless its response carries `Freshness: fresh`: stale and unknown fail alike, with the not-confirmed error below. It is never resent. On a walk, every page must be fresh. A response that maps to an error surfaces that error. A cache-only read always fails, and other methods ignore the mode. |
| omit | No tokens are attached, but capture still runs. For a background poller. |

Read with `require` to confirm a write, and keep the pending state when it fails.
Against a server that sends no tokens, `require` always fails, which is why it's opt-in.
The not-confirmed error isn't a status-mapped error, and it's never retryable. It
carries the `freshness` (stale or unknown) and the HTTP status. Where errors
carry an exit code, its exit code is `api_error`'s (7). Where an SDK's error type is
closed, it is a separate type.

| SDK | Set the mode | Values | Error |
|-----|--------------|--------|-------|
| Go | `fizzy.WithRequestOptions(ctx, fizzy.RequestOptions{Freshness: fizzy.FreshnessRequire})` | `FreshnessAutomatic` (the zero value), `FreshnessRequire`, `FreshnessOmit` | `*fizzy.NotConfirmedError` (`errors.As`): `Freshness`, `HTTPStatus` |
| TypeScript | `{ values: { [FRESHNESS_MODE]: "require" } }` | `"automatic"`, `"require"`, `"omit"` | `NotConfirmedError` (`freshness`, `httpStatus`) |
| Ruby | `Fizzy::RequestOptions.new(freshness: :require)` | `:automatic`, `:require`, `:omit` | `Fizzy::NotConfirmedError` (`freshness`, `http_status`) |
| Swift | `.init().with(FreshnessMode.Key.self, .require)` | `.automatic`, `.require`, `.omit` | `NotConfirmedError` (`freshness`, `httpStatus`), outside `FizzyError` |
| Kotlin | `RequestOptions.with(FreshnessMode.Key, FreshnessMode.Require)` | `Automatic`, `Require`, `Omit` | `NotConfirmedException` (`freshness`, `httpStatus`), outside the sealed `FizzyException` |
| Rust | `RequestOptions::new().freshness(FreshnessMode::Require)` | `Automatic`, `Require`, `Omit` | `Error` with `ErrorCode::NotConfirmed` (`not_confirmed`): `freshness()`, `http_status()` |

Any other value is treated as automatic.

**The jar's handle** serves traffic the SDK doesn't send, such as an app's own
networking, a WebView or a CLI carrying a token across processes. It has three methods:
- `tokens()`: the live tokens, oldest first.
- `absorb(token)`: adds a token as if it had arrived now. A value outside the grammar is
  a `usage` error.
- `clear()`: drops every entry.

| SDK | Handle |
|-----|--------|
| Go | `client.FreshAfter()` (also on an `AccountClient`), a `*fizzy.FreshAfterJar`: `Tokens()`, `Absorb(token) error`, `Clear()` |
| TypeScript | `client.freshAfter`: `tokens()`, `absorb(token)`, `clear()` |
| Ruby | `client.fresh_after`: `tokens`, `absorb(token)`, `clear` |
| Swift | `client.freshAfter`: `tokens()`, `absorb(_:)`, `clear()` |
| Kotlin | `client.freshAfter`: `tokens()`, `absorb(token)`, `clear()` |
| Rust | `client.fresh_after()` (also on an `AccountClient`), a `&FreshAfterJar`: `tokens()`, `absorb(token) -> Result<(), Error>`, `clear()` |

**Browsers.** A browser shows a cross-origin script only the headers the server exposes,
and it preflights a request carrying `Fresh-After`. Until Fizzy exposes `Fresh-After` and
`Freshness` and allows `Fresh-After`, a browser client captures and sends nothing.
Fizzy sends no CORS headers today, so a script on another origin can't call it at all,
with or without these headers. A page on Fizzy's own origin is never preflighted and
sees every header, so tokens and keys work there as they do anywhere else.

The conformance cases are in `conformance/tests/read_your_writes.json`. Each runs one or
more calls first on the same client (`priorCalls`). Two overlapping writes answered in
reverse order are each SDK's own unit test. The contract is basecamp-sdk's SPEC.md §13
"Read-Your-Writes Tokens", with Fizzy's operations.

## Idempotency keys

A create whose response is lost can't be resent safely. The server may have committed
it, and a resend makes a second. `Idempotency-Key` (IETF
draft-ietf-httpapi-idempotency-key-header) fixes that on a server that honours it: the
client names the create before its first send, and the server answers a resend under
that name with what the first attempt created. A resend to a server that ignores the key
is the duplicate the key exists to prevent. So the SDK resends a create only to an
origin that has said it honours keys.

**Which requests carry a key.** Every POST of a generated operation that isn't declared
`idempotent`. Not an idempotent POST (`CloseCard`, `PublishBoard`, ...), not any other
method, and not the storage hop of an upload.

**The key.**
- **A caller's key is sent as given.** A caller's `Idempotency-Key` header (matched
  case-insensitively) goes out exactly as written, on every attempt. The SDK neither
  quotes nor unquotes it. Before sending anything, it refuses with `usage` only a value
  no header can carry: an empty one, one over 257 characters, or one holding a character
  outside `0x20`–`0x7E`.
- **Otherwise the SDK mints one** at the call's first send: a lowercase UUIDv7 as a
  structured-field string, in double quotes (`"0190f3c2-7b1e-7…"`). It is minted once
  per call, outside the retry and 401 loops, so every attempt carries the same value.
  The UUIDv7 carries its own age, so a server can refuse a key older than its window
  without running it.
- **An app that queues writes (an outbox)** mints its own UUIDv7 at the first send,
  persists it with the pending record, and passes it on every send.
- **Under an app executor** the key travels in the request's headers like any header.

**Support, per origin.** Each client, shared with its account clients, knows one of
three things about its API origin: unknown (where it starts), honoured, or not honoured.
- **Honoured:** any response on the API origin carrying `Idempotency-Key-Honored: ?1`,
  whatever its status.
- **Not honoured:** a 2xx on the API origin without that header. A 304 revalidated into
  a 200 doesn't count.
- **Nothing else changes it.** Support lives in memory for the client's lifetime.

**Retry.** A keyed POST becomes retry-eligible while its origin is honoured. This is
read at each retry decision. It then retries under the retry block its operation
declares, with the same key every time. The block covers:
- the block's `retryOn` statuses, a 503 (`idempotency_unavailable`) after its
  `Retry-After` when it carries one;
- a lost response;
- a 409 whose error body has `code` `idempotency_in_progress`: the first attempt is still
  running, and it is retried like a 503, honouring its `Retry-After`.

Any other 409 stays final, as does a 422 `idempotency_key_reused`, which maps as any 422.
Under an app executor, `ExecutorRequest.Idempotent` is true for a keyed POST built while
the origin is honoured, and its retry policy carries the block. An executor that resends
must resend the same key.

**Creates now declare a retry block.** This is Fizzy's departure from its own history.
Every create used to declare `@fizzyRetry(maxAttempts: 1)` as its way of saying "send
once". Every non-idempotent POST except the four session operations (`CreateSession`,
`RedeemMagicLink`, `CompleteSignup`, `CompleteJoin`) now declares `maxAttempts: 3`,
1000 ms exponential backoff, on `[429, 503]`. The block is inert: a POST that isn't
idempotent still gets one attempt in every SDK, and the block applies only once the
origin honours keys. Its `retryOn` leaves out the 500 in Fizzy's usual `[429, 500, 503]`,
because a 500 on a keyed create is an answer: the server ran it and failed. The session
operations keep one attempt and still carry a key.

**Probe on ambiguity.** A keyed POST whose response is lost while support is unknown
sends one probe: a `GetMyIdentity` through the same client.
- A lost response is a network error or timeout once the request may have been sent.
- The probe carries no caller options, no key and no `Fresh-After`, and is made once,
  without retries.
- Only its headers count. Its body, status and any failure are discarded.
- If the probe leaves the origin honoured, the create is resent under the same key.
  Otherwise the create's own failure surfaces, unchanged.

A status is never ambiguous: a 5xx is an answer, and it sends no probe. A client probes
only when a resend could follow, so it never probes:
- more than once per call;
- while support is known;
- under an app executor;
- when the call makes one attempt (a client with retries off or a cap of 1, a call with
  retries off, or an operation that declares one attempt: the session operations);
- when the call's own time is spent: its deadline, the caller's cancellation, or a
  failure to connect at all.

**Refusals.** A server that honours keys may refuse one without running the request. The
SDK reads `code` from Fizzy's error body, `{"error": "...", "code": "idempotency_..."}`:

| Status, `code` | Meaning | The SDK |
|----------------|---------|---------|
| 409 `idempotency_in_progress` | the first attempt is still running | retries (above) |
| 409 `idempotency_outcome_unknown` | an earlier attempt failed after it may have committed | fails with the outcome-unknown error |
| 409 `idempotency_unreplayable` | an earlier attempt succeeded, and its answer can't be replayed | fails with the outcome-unknown error |
| 410 `idempotency_key_expired` | the key is older than the server's window | fails with the outcome-unknown error |
| 400 `idempotency_unsupported` | this operation takes no key | resends once without the key if the SDK minted it; a caller's key fails as any 400 would |

The keyless resend is a new request, and it is never retried itself.

**The outcome-unknown error** says the create may or may not have happened, and names
the key, so a person, an agent or an outbox can check, or resend under the same key.
- It is never retryable.
- It carries `idempotencyKey` (the value sent) and the HTTP status.
- Where errors carry an exit code, it exits 7.
- Where an SDK's codes are an open set, its code is `outcome_unknown`. Where they are a
  closed type a caller may match exhaustively, it keeps `api_error` and is told apart by
  its class.
- Only the refusals above raise it, and Fizzy sends none of them today.

| SDK | Outcome-unknown error | `idempotencyKey` on other errors |
|-----|-----------------------|----------------------------------|
| Go | `*fizzy.Error` with `Code` `outcome_unknown` (`fizzy.CodeOutcomeUnknown`) | `Error.IdempotencyKey` |
| TypeScript | `OutcomeUnknownError` (`idempotencyKey`, `httpStatus`; code `api_error`) | `FizzyError.idempotencyKey` |
| Ruby | `Fizzy::OutcomeUnknownError` (`idempotency_key`, `http_status`) | `Fizzy::Error#idempotency_key` |
| Swift | `OutcomeUnknownError` (`idempotencyKey`, `httpStatus`), outside the closed `FizzyError` | none: a caller that needs the key passes its own |
| Kotlin | `OutcomeUnknownException` (`idempotencyKey`, `httpStatus`), outside the sealed `FizzyException` | `FizzyException.idempotencyKey` |
| Rust | `Error` with `ErrorCode::OutcomeUnknown` (`outcome_unknown`; `ErrorCode` is `#[non_exhaustive]`) | `Error::idempotency_key()` |

**The key on other errors.** Every other error a keyed POST fails with (a network error,
a 5xx, retries exhausted) keeps its type and code, and carries the key it sent. A keyed
create's network error is not retryable, since a blind resend would duplicate on a
server that doesn't honour keys. Swift's `FizzyError.network` stays retryable by its
case. TypeScript is the exception to "keeps its type": a keyed create's lost response,
or the client's own request timeout, used to reach the caller as the fetch's own
`TypeError` or `AbortError`, and is now a `FizzyError` with code `network`. A caller's
own abort still passes through as its `AbortError`.

**Inert until Fizzy opts in.** A server that doesn't know the header ignores it and
sends no `Idempotency-Key-Honored`. So against today's Fizzy:
- the header goes out on those POSTs;
- no create is resent, and the errors are the ones they were, but for TypeScript's lost
  create (above), now a `FizzyError` with code `network` where it was the fetch's own
  error;
- a client that hasn't yet seen a 2xx sends one `GetMyIdentity` after a create's
  response is lost.

**Go and keep-alive replay.** Go's `net/http` treats a request carrying `Idempotency-Key`
as safe to replay, and resends it on its own when a kept-alive connection closes under
it. While support is unknown, the Go SDK sends a keyed POST so `net/http` can't replay
it:
- it drops the request's `GetBody`;
- on a bodiless create (`PostponeCard`, `PublishCard`, `SelfAssignCard`,
  `MoveColumnLeft`, `MoveColumnRight`, `ConfirmEmailAddressChange`,
  `CreateUserDataExport`), it writes the header name as `idempotency-key`, which
  `net/http` doesn't recognise. The name is case-insensitive on the wire.

Dropping `GetBody` has two costs:
- Such a POST can't follow a 307 or 308. The SDK never follows a write's redirect anyway
  (MIGRATING, v0.5.0), and Fizzy sends none to HTTPS clients.
- Over HTTP/2, a create with a body that hit a GOAWAY or REFUSED_STREAM after its body
  was written is no longer resent by `net/http`. A server sends a GOAWAY when it restarts,
  at a deploy, and these errors mean the server never processed the stream. Such a create
  now fails with a network error that isn't retryable and carries its key, and the client
  sends the probe.
  This holds only while the origin's support is unknown or not honoured. Once it
  advertises `Idempotency-Key-Honored`, the guard leaves `GetBody` in place and HTTP/2
  resends such a create again.

The conformance cases are in `conformance/tests/idempotency_key.json`. The UUIDv7 layout
is each SDK's own unit test. The contract is basecamp-sdk's SPEC.md §13 "Idempotency
Keys", with `GetMyIdentity` for its probe.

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

## License

MIT
