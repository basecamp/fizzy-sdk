# Fizzy SDK

Official multi-language SDK for the [Fizzy](https://fizzy.do) API.

## Languages

### Go

```go
import "github.com/basecamp/fizzy-sdk/go/pkg/fizzy"

client := fizzy.NewClient(cfg, fizzy.NewStaticTokenProvider(token))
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
account = client.for_account("12345")

boards = account.boards.list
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
let account = client.forAccount("12345")

let boards = try await account.boards.list()

// One page at a time: `next` is a plain String? to persist and pass back
// (nil or "" reads the first page).
let page = try await client.boards.listPage(accountId: "12345")
if let next = page.next {
    let more = try await client.boards.listPage(accountId: "12345", continuation: next)
}
```

### Kotlin

```kotlin
val client = FizzyClient {
    accessToken("tok_...")
}
val account = client.forAccount("12345")

val boards = account.boards.list()
```

One page at a time (`Page<T>`; a null or empty `continuation` reads the first page):

```kotlin
val page = account.boards.listPage()
page.forEach { println(it.name) }
val later = page.next?.let { account.boards.listPage(continuation = it) }
```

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

## Single-page reads

Every list operation the spec marks `Link`-paginated (`x-fizzy-pagination` style
`link`, thirteen today) has a way to read every page: the list method walks them in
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
  pages themselves. Known limitation: a page that answered from another path after a
  redirect hands out a continuation on that path, which the original parameters then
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

## License

MIT
