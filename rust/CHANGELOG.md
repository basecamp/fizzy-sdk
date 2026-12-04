# Changelog

Rust-specific notes for the `fizzy-sdk` crate. Release notes for every language are on
the [GitHub releases](https://github.com/basecamp/fizzy-sdk/releases); this file carries
what a Rust consumer needs to know before upgrading.

## Unreleased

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
  generated `*_at` field changes type with it.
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
