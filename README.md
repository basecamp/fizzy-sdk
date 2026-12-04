# Fizzy SDK

Official multi-language SDK for the [Fizzy](https://fizzy.do) API.

## Languages

### Go

```go
import "github.com/basecamp/fizzy-sdk/go/pkg/fizzy"

client := fizzy.NewClient(cfg, fizzy.NewStaticTokenProvider(token))
account := client.ForAccount("12345")

boards, err := account.Boards.List(ctx, nil)
```

### TypeScript

```typescript
import { createFizzyClient } from "@37signals/fizzy";

const client = createFizzyClient({ accessToken: "tok_..." });
const account = client.forAccount("12345");

const boards = await account.boards.list();
```

### Ruby

```ruby
require "fizzy"

client = Fizzy.client(access_token: "tok_...")
account = client.for_account("12345")

boards = account.boards.list
```

### Swift

```swift
import Fizzy

let client = FizzyClient(accessToken: "tok_...", userAgent: "MyApp/1.0")
let account = client.forAccount("12345")

let boards = try await account.boards.list()
```

### Kotlin

```kotlin
val client = FizzyClient {
    accessToken("tok_...")
}
val account = client.forAccount("12345")

val boards = account.boards.list()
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
`link`, thirteen today) walks its pages for you. Each also has a **page sibling** that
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
  total_count : Integer?   -- X-Total-Count; null when absent (Fizzy sends none today)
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
     method builds from params (path parameters and filters).
  2. Otherwise:
       a. If continuation does not parse as an absolute URL (scheme and host)
          -> usage error.
       b. If its origin is not the configured base URL's origin -> usage error.
       c. request <- GET continuation, verbatim. Query filters in params are
          ignored: the continuation carries the query of the read it continues.
     Both checks run before any request is sent.
  3. Send request through the operation's ordinary path: the same auth, headers,
     hooks (the operation info names the walking operation), retry policy and
     error mapping. Exactly one request, plus the retries a GET already gets.
  4. items <- the response's array.
  5. If the response has a Link rel="next": next <- that target resolved against
     the response URL; if next's origin differs from the request's, fail as the
     walk fails for a cross-origin Link. Otherwise next <- null.
  6. total_count <- X-Total-Count as an integer, or null.
END
```

- **No item cap.** A page sibling takes no `maxItems`: trimming a page and then
  handing out its continuation would skip the trimmed items for good.
- **Both ends are checked.** The continuation is server-written when produced and
  caller-held when followed, and a persisted one is input whoever can write the
  caller's storage controls. Same-origin is the boundary, not same-path: a tampered
  continuation can name another path on the configured origin, which is a GET the
  caller's credentials could already make, and it fails decoding as the wrong type.
- **One code path.** The walk reads its first page with the sibling's request and
  follows `Link` with the same resolution and origin check, so the two cannot
  disagree about what the next page is.

The `page-read` cases in `conformance/tests/pagination.json` hold every SDK to this.
The same contract, with the same names, is in basecamp-sdk's SPEC.md §8
"Single-Page Reads".

## License

MIT
