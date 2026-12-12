# Fizzy Rust SDK

The Rust client for the [Fizzy](https://fizzy.do) API. Types, routes and service methods are
generated from the Smithy model in the repository's `spec/` directory, so what the crate offers
is what Fizzy serves. Everything else — authentication, retries, pagination, the response cache,
hooks — is the plumbing they share.

[crates.io](https://crates.io/crates/fizzy-sdk) · [docs.rs](https://docs.rs/fizzy-sdk) ·
[repository](https://github.com/basecamp/fizzy-sdk)

## Install

```sh
cargo add fizzy-sdk tokio --features tokio/macros,tokio/rt-multi-thread
```

The client is async on Tokio, with `rustls` for TLS and no OpenSSL link. Requires Rust 1.88 or
newer.

| Feature   | Default | What it adds                                                          |
|-----------|---------|-----------------------------------------------------------------------|
| `reqwest` | yes     | The shipped HTTP client. Off, supply your own `HttpClient`.           |
| `rustls`  | yes     | TLS for the shipped client. The only backend; there is no native-tls. |
| `tracing` | yes     | One `tracing` span per operation, carrying the status and request id.   |

## Authenticate

Fizzy speaks two credentials and no OAuth. A bearer token, for scripts, CLIs and anything that
already holds one:

```rust,no_run
use fizzy_sdk::{Client, Config, StaticTokenProvider};

# fn main() -> Result<(), fizzy_sdk::Error> {
let token = std::env::var("FIZZY_TOKEN").unwrap_or_default();
let client = Client::new(Config::default().with_env(), StaticTokenProvider::new(token))?;
# Ok(())
# }
```

A session token, for the mobile and web shells that signed in with a magic link:

```rust,no_run
use fizzy_sdk::{Client, Config};

# fn main() -> Result<(), fizzy_sdk::Error> {
let client = Client::builder(Config::default())
    .session_token(std::env::var("FIZZY_SESSION").unwrap_or_default())
    .build()?;
# Ok(())
# }
```

And the magic-link flow that produces one. `create_session` asks Fizzy to email a code and keeps
the pending token the answer carries; `redeem` sends the code back with it. A process that
finishes the flow later resumes it with `MagicLinkFlow::resume` and the pending token, or with
`MagicLinkFlow::resume_from_builder` to keep a builder of its own: a request executor set with
`ClientBuilder::executor` then sends the redeem, carrying the pending cookie. The flow signs in
before there are credentials, so it never sends the client's own: each request it makes sets
`ExecutorRequest::skip_auth`, and a wrapped `DefaultExecutor` then runs no auth strategy, so the
only credential on the wire is the flow's pending cookie on the redeem.

```rust,no_run
use fizzy_sdk::{Client, Config, MagicLinkFlow};

# async fn run(email: &str, code: &str) -> Result<(), fizzy_sdk::Error> {
let flow = MagicLinkFlow::new(Config::default())?;
flow.create_session(email).await?;
// ...the person reads the code out of the email...
let session = flow.redeem(code).await?;
let client = Client::builder(Config::default())
    .session_token(session.session_token)
    .build()?;
# Ok(())
# }
```

`Config::with_env` reads `FIZZY_API_URL`, `FIZZY_ACCOUNT`, `FIZZY_CACHE_DIR` and
`FIZZY_CACHE_ENABLED`, the same variables the Go SDK reads. The token itself is the
application's to keep: implement `TokenProvider` over your own store, or `AuthStrategy` to set
the headers outright.

## Local development over plain HTTP

A client sends only over HTTPS, except to this machine (`localhost`, `127.0.0.1`, `::1`,
`*.localhost`). A phone on the LAN, or a CLI or MCP server talking to a Fizzy on another box,
reaches a development Fizzy by a LAN name over plain HTTP instead. Name those hosts with
`ClientBuilder::development_http_hosts`, behind your application's own development flag, and
**set it only in debug builds**:

```rust,no_run
use fizzy_sdk::{Client, Config, MagicLinkFlow};

# fn main() -> Result<(), fizzy_sdk::Error> {
// The development Fizzy in debug builds; the default HTTPS origin, with no HTTP
// exception, in release builds.
fn builder() -> fizzy_sdk::ClientBuilder {
    if cfg!(debug_assertions) {
        Client::builder(Config::default().with_base_url("http://fizzy.10.0.1.1.nip.io:3006"))
            .development_http_hosts(["fizzy.10.0.1.1.nip.io"])
    } else {
        Client::builder(Config::default())
    }
}

let client = builder().access_token("token").build()?;

// Signing in to the same Fizzy: the flow takes the builder, development hosts and all.
let flow = MagicLinkFlow::from_builder(builder())?;
# let _ = (client, flow);
# Ok(())
# }
```

Each entry is a bare host (no scheme, port, path, userinfo or wildcard), matched exactly and
case-insensitively at any port; a malformed one fails `build` with `usage`. Listing
`fizzy.10.0.1.1.nip.io` admits neither `storage.fizzy.10.0.1.1.nip.io` nor anything else. It
exempts those exact hosts from HTTPS only, as localhost already is, and not from any same-origin
check: a credential, a redirect or a pagination `Link` still goes only to the base URL's origin,
and an `https` base never follows one down to a listed `http` host. Nothing reads the list from
the environment or a config file. It is the SDK's counterpart of Apple ATS's
`NSExceptionDomains` and Android's `network_security_config` `cleartextTrafficPermitted`,
which a mobile app needs as well.

## Use it

Most of Fizzy lives under an account. `for_account` scopes a client to one; the handful of
routes outside an account — sessions, identity, access tokens, signup — hang off the client
itself.

```rust,no_run
use fizzy_sdk::models::{CreateBoardRequestContent, CreateCardRequestContent};
use fizzy_sdk::{Client, Config, StaticTokenProvider};

# async fn run() -> Result<(), fizzy_sdk::Error> {
let client = Client::new(Config::default(), StaticTokenProvider::new("tok_..."))?;
let account = client.for_account("999")?;

let boards = account.boards().list().await?;   // a Page: derefs to the Vec it wraps
for board in boards.iter() {
    println!("{} ({})", board.name, board.id);
}

let board = account.boards().create(&CreateBoardRequestContent {
    name: "Launch".into(),
    ..Default::default()
}).await?;

account.cards().create(&CreateCardRequestContent {
    board_id: board.id.clone(),
    title: "Write the announcement".into(),
    ..Default::default()
}).await?;

let me = client.identity().get_my_identity().await?;
# Ok(())
# }
```

### Services

One handle per resource: `access_tokens`, `identity`, `sessions` on the client; `account`,
`boards`, `cards`, `columns`, `comments`, `devices`, `identity`, `notifications`, `pins`,
`reactions`, `search`, `steps`, `tags`, `uploads`, `users`, `webhooks` on the account.

Every operation the model describes is generated, named for the operation with the service's
noun dropped: `ListBoards` is `boards().list()`, `ListClosedCards` is
`boards().list_closed(board_id)`, `MarkCardRead` is `cards().mark_read(card_number)`. Operation
ids, methods, paths, retry policies and pagination styles are all public data in
`fizzy_sdk::routes`; naming overrides live in `rust/generator/names.toml`.

Request bodies are plain structs that derive `Default`, built with `..Default::default()`.
Responses are `#[non_exhaustive]`: a field Fizzy adds later is not a breaking change.

### Pages and streams

A paginated list operation — the fourteen the model marks `Link`-paginated, `boards().list()`
among them — answers a `Page<T>`: the decoded body, plus the `Link` header Fizzy sent. A list
the API serves whole (`columns().list()`, `steps().list()`, …) answers its `Vec` directly.
Walk pages one at a time, or as a `Stream` of pages or items that reads lazily as it is polled
(`cargo add futures-util` for the stream adapters).

```rust,no_run
use fizzy_sdk::{Client, Config, StaticTokenProvider};
use futures_util::TryStreamExt;

# async fn run() -> Result<(), fizzy_sdk::Error> {
let client = Client::new(Config::default(), StaticTokenProvider::new("tok_..."))?;
let account = client.for_account("999")?;

let first = account.boards().list().await?;
if let Some(second) = client.next_page(&first).await? {
    println!("{} more boards", second.len());
}

let mut cards = std::pin::pin!(client.items(account.boards().list_closed("b1").await?));
while let Some(card) = cards.try_next().await? {
    println!("{}", card.title);
}
# Ok(())
# }
```

A `Link` pointing off the configured origin is refused as a usage error rather than followed,
and a walk stops at the client's page limit (10,000 by default). For a path the model does not
cover, `get_all` reads every page as raw JSON.

Each of those fourteen also has a page sibling, named with `_page` (`boards().list_page`,
`cards().list_column_cards_page`, …), that sends exactly one request and never follows.
`Page::next()` is the continuation: the next page's absolute URL as a plain string, to store
and hand back later; it is `None` on the last page, which is where a caller stops. An absent or
empty continuation passed to a page sibling reads the first page; a continuation that is not an
absolute URL on the base URL's origin is refused as a usage error before anything is
sent, and its filters are ignored, since the continuation carries the query it continues.

```rust,no_run
# async fn run(account: fizzy_sdk::AccountClient, saved: Option<String>) -> Result<(), fizzy_sdk::Error> {
let page = account.boards().list_page(saved.as_deref()).await?;
println!("{} boards, more: {}", page.len(), page.has_next());
let saved: Option<String> = page.next().map(str::to_string);   // persist, resume later
# Ok(())
# }
```

## Uploads

`account.uploads().upload(source, options)` puts a file into Fizzy in one call: it hashes
the file, creates the direct upload, then PUTs the bytes to the storage URL Fizzy answered.
The `UploadedFile` it returns carries the `signed_id` a card's image and a user's avatar
(`UpdateUserRequestContent::avatar`) take, and
`rich_text_tag(caption)` renders the `<action-text-attachment>` that embeds the file in a
description or comment.

```rust,no_run
use fizzy_sdk::uploads::{UploadOptions, UploadSource};

# async fn run(account: fizzy_sdk::AccountClient) -> Result<(), fizzy_sdk::Error> {
let uploaded = account
    .uploads()
    .upload(
        UploadSource::file("chart.png"),
        UploadOptions::new().on_progress(|sent, total| eprintln!("{sent}/{total}")),
    )
    .await?;
let body = format!("<p>Q3</p>{}", uploaded.rich_text_tag(Some("Q3 chart")));
# let _ = body;
# Ok(())
# }
```

A source is bytes (`UploadSource::bytes`, with a filename), a file, or a stream factory with
its exact length (`UploadSource::stream`). Each is read once to hash it before anything is
sent and again for each attempt of the PUT, so a stream that can be read only once is refused
up front. The PUT sends exactly the byte size that was hashed: a source that ends short of it
or fails to read is a `usage` error and is not resent, and one that grew is cut at that size.
A source that yields other bytes when sent than when hashed (a file rewritten meanwhile) is
refused by the storage service, which checks them against the checksum the upload was created
with, and that 422 is the upload's error. A 2xx from storage is the upload. The content type
defaults to the one the filename's extension names.

The PUT carries only the headers Fizzy answered with and an exact `Content-Length`: never
the client's credentials, request options, executor or hooks, even when the storage URL is on
Fizzy's own origin. It follows no redirect, is resent from the first byte on a network
failure or 429/502/503/504 under the client's retry settings, and no error names more of the
signed URL than its origin. A 403, 404 or 422 from storage carries a hint (the URL may have
expired; start a new upload). The PUT goes out on `ClientBuilder::storage_http_client`'s
client when one is named, else on the shipped client; without the `reqwest` feature, name one.

The PUT is bounded wherever no bytes move, never as a whole, so a large file on a slow link
still goes: the shipped client gets 40 seconds to connect (the TCP dial, the TLS handshake and
a proxy's `CONNECT` share one budget in reqwest), and on any client the upload allows two
minutes in which the transport takes no piece of the file, or the storage service doesn't
answer once the last piece is handed over. Time spent reading your source isn't counted, and
the answer's body is never read, so only its status is waited for. A stall, or the connect
bound lapsing, is a retryable `network` error with `is_timeout()` true and a hint naming the
phase ("connecting to the storage service", "sending the file", "waiting for the storage
service to answer"), resent like any network failure: a storage host that never answers costs
two minutes per attempt plus backoff. `ClientBuilder::timeout` bounds API requests, not this
PUT; a named client's own timeouts still apply to it.

## Downloads

`account.uploads().download(url)` fetches a file Fizzy serves behind an authenticated URL: a
rich-text attachment's `url`, an export's `download_url`, or any other blob URL on the API.
The `DownloadResult` it returns carries the `body` as a stream, `content_type` and
`content_length` (`None` when unknown), and `filename`.

```rust,no_run
# async fn run(account: fizzy_sdk::AccountClient) -> Result<(), fizzy_sdk::Error> {
let mut file = account
    .uploads()
    .download("/999/rails/active_storage/blobs/redirect/abc/report.pdf")
    .await?;
let mut out = Vec::new();
while let Some(chunk) = file.body.chunk().await? {
    out.extend_from_slice(&chunk);
}
std::fs::write(&file.filename, out).ok();
# Ok(())
# }
```

The URL is a path beginning with a single `/`, resolved against the base URL, or an absolute
`http` or `https` URL, whose origin is replaced by the base URL's (path and query kept,
fragment dropped). Anything else, a control character included, is a `usage` error before any
request. The URL names its account; the account client's is not added. `filename` is the last
non-empty path segment, percent-decoded once, or `download` when that would name a directory
(empty, `.`, `..`, or holding `/` or `\`). A user's `avatar_url` is not a download URL:
it redirects twice, and hop 2 follows no redirect.

**Hop 1** is a `GET` to the API carrying the client's credentials and `User-Agent`: no JSON
headers, no request options, no ETag cache, no redirect followed. It is resent on a network
failure and on 429, 502, 503 and 504 under the client's retry settings (`Retry-After` honoured
up to `max_retry_after`); a 500 is not, and is not retryable. The request hooks see it at its
origin alone. Under a request executor it is one `execute` whose retry policy excludes 500; an
executor that followed the redirect itself has fetched the file. A redirect to Fizzy's sign-in
is `auth_required`; a `Location` that is missing, doesn't parse, carries a username or password,
or isn't `https` (plain `http` only where the client allows it for its base URL) is an
`api_error` with the redirect's status that renders none of it. A 2xx is the file itself.

**Hop 2** is one `GET` of the redirect's target on the client the upload PUT uses
(`ClientBuilder::storage_http_client`'s, else the shipped one), carrying the `User-Agent` alone:
no credentials, executor or hooks. It is never resent and follows no redirect ("redirect N on
the signed download hop is not followed"); any other non-2xx is "download failed with status
N", its body unread. No error, hook or log line renders the target past its origin.

**Bounds, as Rust has them.** On the shipped client, `ClientBuilder::timeout` (30 s by default)
bounds hop 1 until its answer has come, and the reading of a failure's diagnostic body; a 2xx's
body is yours to read for as long as it takes. A client named with `ClientBuilder::http_client`
keeps its own timeouts for hop 1. Hop 2 is bounded wherever no bytes move, never as a whole:
the shipped storage client has 40 seconds to connect (the TCP dial, the TLS handshake and a
proxy's `CONNECT` share one budget); on any client, the download allows two minutes from the
request going out until the answer (connect time included, since the transport can't tell the
phases apart), and two minutes for each read of the body to get a byte. Time you spend
between reads isn't counted. A stall is a retryable `network` error with `is_timeout()` true and a
hint naming the phase and the storage origin, from the call or from a read of the body: "stalled:
no bytes moved for 2m while waiting for the storage service to answer" or "… while reading the
file from the storage service", and "timed out while connecting to the storage service" when
the storage client's own connect bound lapses.
Dropping the body, read or not, closes the connection.

Two things differ from the contract on the wire. reqwest adds `Accept: */*` to every request that
names no `Accept` and offers no way to drop it, so both hops carry it on the shipped client; it
asks for no particular type, as no `Accept` would. And under the default executor
(`Client::default_executor`), a 2xx from hop 1 is read whole before it is handed over, bounded by
`max_response_body_bytes`, since the executor answers a body of bytes.

## Errors

Every call answers `Result<_, fizzy_sdk::Error>`. An error carries a code, a message, a hint
when the server gave one, the HTTP status, the `X-Request-Id`, and whether a resend could have
helped.

```rust,no_run
use fizzy_sdk::{Client, Config, ErrorCode, StaticTokenProvider};

# async fn run() -> Result<(), fizzy_sdk::Error> {
let client = Client::new(Config::default(), StaticTokenProvider::new("tok_..."))?;
match client.for_account("999")?.boards().get("nope").await {
    Ok(board) => println!("{}", board.name),
    Err(error) if error.code() == ErrorCode::NotFound => println!("no such board"),
    Err(error) => {
        eprintln!("{error} (status {:?}, request {:?})", error.http_status(), error.request_id());
        std::process::exit(error.exit_code());
    }
}
# Ok(())
# }
```

Codes: `usage`, `not_found`, `auth_required`, `forbidden`, `rate_limit`, `network`, `api_error`,
`validation`, `ambiguous`, `cache_miss` — the same set, and the same CLI exit codes, as every
other Fizzy SDK. A 401 is terminal: Fizzy has no refresh token to try. `cache_miss` (exit 11) is
a cache-only read (`Cache-Control: only-if-cached`) that nothing stored could answer: a 504 to
such a request, or a request executor's `ExecutorError::CacheMiss`. It is never retried.

## Retries

Each operation carries its own retry policy from the model — how many attempts in total, the
base delay, which statuses to resend on — and the client follows it on the first request and on
every page after. `Retry-After` is honored, in seconds or as an HTTP date, up to
`max_retry_after`. A `POST` is never resent unless the model marks the operation idempotent; a
raw call can say so with `RetryOptions::idempotent`, or opt out with
`RetryOptions::no_retry`. Retries back off exponentially with jitter. On the builder,
`max_attempts` is a ceiling over every route's budget (3 by default, counting the first
request), `max_delay` caps every backoff, a route's first one included (set it below `base_delay` and
the first wait shrinks to it) — a `Retry-After` the server sends is honored as is, up to
`max_retry_after` —,
`max_jitter` bounds the randomness, and `base_delay` is the first backoff for raw calls,
which have no route to read one from.

## Hooks and tracing

`Hooks` is told when an operation starts and ends, when each attempt goes out and what it
answered, and before each resend; `on_operation_gate` may refuse a call before it is sent.
An attempt is one exchange as the SDK sees it: the redirect hops it follows inside are not
reported one by one. Credentials stay out of it: a hook is handed the method, URL, attempt,
status and timing, never the `Authorization` or `Cookie` header, and the crate's own logging
redacts both. A URL can still carry something the application considers sensitive — a
confirmation token in a path, say — so log the parts you mean to. `NoopHooks` does nothing
and `ChainHooks` runs several in order.

```rust,no_run
use fizzy_sdk::observability::{Hooks, RequestInfo, RequestResult};
use fizzy_sdk::{Client, Config};

struct LogStatuses;

impl Hooks for LogStatuses {
    fn on_request_end(&self, info: &RequestInfo, result: &RequestResult<'_>) {
        println!("{} attempt {} -> {:?} in {:?}", info.method, info.attempt, result.status, result.duration);
    }
}

# fn main() -> Result<(), fizzy_sdk::Error> {
let client = Client::builder(Config::default())
    .access_token("tok_...")
    .hooks(LogStatuses)
    .build()?;
# Ok(())
# }
```

With the `tracing` feature (on by default) every operation runs inside a span named
`fizzy.operation`, whose `operation` field names the call — filter on the field, not the span
name — alongside the service, and the HTTP status and request id as they are known;
each resend is a debug event on that span with the attempt number. Subscribe with any
`tracing` subscriber; the SDK depends on none.

## Per-call request options

`RequestOptions` changes what one call sends without a new client. A scope carries it:
`AccountClient::with_request_options` for account operations, `Client::with_request_options`
for the account-free ones (identity, sessions, devices, access tokens) and
`MagicLinkFlow::with_request_options` for sign-in. Every generated operation, page sibling,
walk and raw verb on that scope carries the options on every request it makes: each retry
attempt, each same-origin redirect hop and every page of a walk. A walk keeps the options of
the read that fetched its first page, whichever client reads the pages after it.

- `header(name, value)` adds a caller header. The SDK's own headers are refused
  (`Authorization`, `Cookie`, `User-Agent`, `Accept`, `Content-Type`), as are transport
  headers (`Host`, `Content-Length`, `Transfer-Encoding`, `Connection` and the like), names
  that are not HTTP tokens, values with CR, LF or NUL, and two names that differ only in case.
  Each refusal is a `usage` error raised before any request is sent.
- `value(T)` carries an opaque value for your `HttpClient` to read in `send_with_options`. It
  is never sent unless your transport sends it. One type is the SDK's own: `CachePolicy`
  (below).
- `configure(f)` runs last on each request, after the SDK's own headers and yours. It may
  change the path, query or headers. If it changes the origin or the method, the request is
  refused with `usage` and nothing is sent.

A call carrying a caller header (a request option's, or one added with `Operation::header`) or a
`configure` hook bypasses the `ETag` cache. Its conditional
headers are its own, and a 304 it gets is an error like any other non-2xx. Values alone leave
the cache in use.

```rust,no_run
use fizzy_sdk::RequestOptions;

# async fn run(account: fizzy_sdk::AccountClient) -> Result<(), fizzy_sdk::Error> {
let tagged = account.with_request_options(RequestOptions::new().header("X-Request-Tag", "sync-42"));
let board = tagged.boards().get("42").await?;
# Ok(())
# }
```

## Caching

Reads can be cached by `ETag`: a repeat request sends `If-None-Match`, and a 304 answers from
the cache without a body on the wire. An entry keeps the response's `Link` and `X-Total-Count`
with its body, so a page answered by a 304 that omits them still reports its next page and
count; a 304 that sends its own wins, and becomes what the entry holds. `Config::default().with_env().with_cache_enabled(true)`
turns it on with the file cache in the directory `FIZZY_CACHE_DIR` names — `with_env` is what
reads the variable; without it the platform default directory is used, or
`Config::with_cache_dir` sets one. `ClientBuilder::cache` takes any `ResponseCache`, and
`fizzy_sdk::cache::InMemoryCache` is one. A read that carries a validator of its own (an
`If-None-Match` or `If-Modified-Since` request option header, or one in the headers handed to the
default executor) leaves the cache out: the 304 is the caller's, and the validator goes along
every same-origin redirect hop, where the cache's own is left behind.

An entry is keyed on the URL and every credential the SDK sees on the request when it builds
it (`Authorization`, `Cookie` and any other header the client's auth strategy sets, by name
and value), so a token and a cookie session never share one. A request handed to
`Client::default_executor()` is keyed on every header it was handed as well (all but
`If-None-Match`, `If-Modified-Since`, `Cache-Control` and `Content-Length`), so a wrapper
that hands a per-call header, a trace id say, never hits the cache. A header your
`HttpClient` adds is not part of the key. A 401, 403, 404 or 410
removes the entry, and an answer that came through a redirect is neither stored nor answered
from it.

A read chooses how it uses the cache with the request option `CachePolicy`, a value under the
SDK's own key: `Default` revalidates as above; `CacheOnly` answers from the cache without
sending anything, and is `cache_miss` when nothing is stored or the cache steps aside for the
call (a caller header or `configure`); `NetworkOnly` goes to Fizzy (`Cache-Control: no-cache`
with the stored validator) and stores what comes back. A walk's later pages carry the first
page's policy. Without a cache, a GET under `CacheOnly` or `NetworkOnly` carries
`Cache-Control: only-if-cached` or `no-cache` instead, set before your own headers so a
`Cache-Control` you send wins, and your `HttpClient` or executor gets the value too. The policy
has no effect on anything but a GET.

```rust,no_run
use fizzy_sdk::{CachePolicy, RequestOptions};

# async fn run(account: fizzy_sdk::AccountClient) -> Result<(), fizzy_sdk::Error> {
let offline = account.with_request_options(RequestOptions::new().value(CachePolicy::CacheOnly));
let boards = offline.boards().list().await?;
# Ok(())
# }
```

## Bring your own HTTP client

Everything the SDK sends goes through one `HttpClient`. The shipped one wraps `reqwest`; a shell
that already has an HTTP stack implements the trait — one method, `send`, over the `http`
crate's request and response types, with a streaming body — and hands it to
`ClientBuilder::http_client`. A call carrying `RequestOptions` goes through `send_with_options`
instead, which by default calls `send`. Implement it to read the options' values, and forward
it from any wrapper that delegates to another `HttpClient`. `send_stream` sends a file or stream
body handed to the default request executor (below); it defaults to reading the body whole and
calling `send`, and the shipped client streams it. Build with `--no-default-features` to leave `reqwest` out
entirely. An implementation must not follow redirects: the SDK does that itself so credentials
stay on the Fizzy origin, and only for a GET or HEAD. A redirect answering any other method is
never followed, on any origin: once the off-origin and userinfo refusals have passed it, the 3xx
is the answer, `api_error` carrying its status and `X-Request-Id`, not retried, with nothing
sent to its `Location` (resending a write there applies it to something the caller never
chose; turning it into a GET reads that back as the write's success).

## Request executor

An app that owns its networking (its own cache, its own retry, an offline queue) replaces the
SDK's whole send path with `ClientBuilder::executor`. The client still builds each request,
checks the caller's headers, fires the hooks and maps the answer onto `Error`; the executor
sends it.

| Item | What it is |
|------|------------|
| `RequestExecutor` | The trait: `execute(ExecutorRequest) -> Result<ExecutorResponse, ExecutorError>`, and `supports_upload_progress()` (default `false`). |
| `ExecutorRequest` | `operation`, `method`, `url`, `headers` (`User-Agent`, `Accept`, `Content-Type`, the caller's; no `Authorization`), `body`, `idempotent`, `request_options`, `skip_auth` (send without the client's auth strategy; set by `MagicLinkFlow`), and `retry_policy()` / `with_retry_policy()`. |
| `ExecutorResponse` | `status`, `headers`, `body`, `url` (`with_url`) when it followed a redirect, and `not_modified` (`with_not_modified`) when it is a revalidation. |
| `RequestBody` | `bytes`, `file` or `stream`, with `with_length` and `on_progress`; `open` / `open_with_progress` read it. |
| `ExecutorError` | `CacheMiss` (`cache_miss`), `Timeout` (a retryable `network` error, `is_timeout()`), `Other(box)` (a `network` error, not retryable, whose `executor_error()` is that same box: the app's error gains no classification from the SDK; an SDK `Error` boxed here surfaces as itself). |
| `DefaultExecutor` | The SDK's own stack, from `Client::default_executor()`, to wrap. |
| `executor_conformance::run` | The suite to run an executor against (feature `executor-conformance`). |

Under an app executor the client sends each request once: no credentials (given ones are
accepted and unused), no retries, no redirects, no `ETag` cache. A walk is one `execute` per
page. Return the final response whatever its status: a 401 or a 503 is an answer, mapped as
the SDK maps its own. A status outside 200–599 is refused as `usage`. A 304 you hand back is
`api_error`, because the client sent no validator; an executor that revalidates answers with
its stored 200. A request options `configure` hook is refused, since the executor builds its own
request. Cancellation is dropping the future. `ClientBuilder::http_client` or
`ClientBuilder::cache` beside an executor is refused at `build`, and so is
`Config::cache_enabled` set to `true` (`FIZZY_CACHE_ENABLED` through `Config::with_env` too).

An executor with a cache of its own that revalidated a stored response, and was answered 304,
returns the stored 200 marked with `ExecutorResponse::with_not_modified`. The SDK reads the mark
only on a GET answered 2xx and reports it to the hooks as `RequestResult::from_cache`; a 304
handed back is still an `api_error`. Mark only a response the origin answered 304 for this
request, never one the cache served as fresh or a cache-only answer: set wrongly, it hides a
change. Leaving it unset costs only that report.

`Client::default_executor()` hands out a client's own stack (credentials, retries, redirects,
`ETag` cache, `HttpClient`), with none of its hooks, so an executor can wrap it. The resilience
hooks (breaker, bulkhead, rate limiter) act on the client that carries them: install them on the
client built on the executor. Its answers carry `not_modified` when its `ETag` cache answered the
origin's 304, so a wrapper that returns them unchanged reports the revalidation, and one that
builds its own response sets the flag itself. A cache-only read its cache answered sends nothing
and is not marked, and neither is a 304 that came through a redirect, which the cache never
answers.

```rust,no_run
use async_trait::async_trait;
use fizzy_sdk::{
    Client, Config, DefaultExecutor, ExecutorError, ExecutorRequest, ExecutorResponse,
    RequestExecutor,
};

struct Logged(DefaultExecutor);

#[async_trait]
impl RequestExecutor for Logged {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        println!("{} {}", request.method, request.operation.operation);
        self.0.execute(request).await
    }
}

# fn main() -> Result<(), fizzy_sdk::Error> {
let stack = Client::builder(Config::default()).access_token("tok_...").build()?;
let client = Client::builder(Config::default())
    .executor(Logged(stack.default_executor().expect("a client with its own stack")))
    .build()?;
# Ok(())
# }
```

An executor follows no redirect of a write either: the 3xx answering a PATCH, POST, PUT or
DELETE comes back as the answer, as `DefaultExecutor` returns it (an executor that rejects it
with the SDK's own `api_error` carrying its status passes too), and nothing goes to its
`Location`. An executor with a store keeps
what the origin sent: a 5xx leaves a stored copy as it was, and a redirect is stored as the
redirect (or not at all), never as a 200 with the redirect's empty body.

Check an executor with `fizzy_sdk::executor_conformance::run(executor).await`, which reports
each case: sends-as-given, statuses-pass-through, non-idempotent-once,
write-redirect-not-followed (a PATCH's 302, a POST's 307 and a client's board update answered
302 each reach the server once, with nothing sent to the `Location`), cache-miss, revalidation,
error-keeps-stored (through a client, a board read stored under `CachePolicy::NetworkOnly`,
then read under `CachePolicy::CacheOnly`; after a 503 and a 500 a cache-only read that hit
before hits again with the body the server sent, byte for byte, and one that missed misses),
redirected-read-whole (a board read answered by a long-lived same-origin 302 and executed three
times: each answer is that 302 or its target's 200 with the target's body, never the 302's
empty body kept as a 200), streaming-body, cancellation, errors-pass-through, not-modified. The
suite bounds no case: an executor that retries a failing read under its own policy only makes
the run longer, and the server answers every attempt alike, so retries never change a verdict.
The last executes one resource
twice directly, then primes a second and reads it again cache-only (`only-if-cached`, which the
loopback server answers 504): a response marked `not_modified` fails unless the server answered
the last request that execute sent 304, and the response is the stored 200. So a cache-only
answer is never marked.

## Resilience

A circuit breaker, a bulkhead and a rate limiter are available in `fizzy_sdk::resilience`,
configured through `ResilienceConfig` and installed as hooks. All three are off unless asked
for. Response bodies are capped at 10 MB and error bodies at 10 KB, so a misbehaving server
cannot exhaust memory.

## Resolving Fizzy URLs

`account.resolve_url(url, origins)` tells you, offline, which modeled read a Fizzy URL
addresses, so a pasted link needs no hand-written matcher. Every URL is a value
(`Resource`, `OtherAccount`, `Unrecognized`, `Foreign`, `Invalid`); only a malformed
entry in `origins` (extra development or staging origins) is an error.

```rust,no_run
use fizzy_sdk::{ResolvedUrl, ResourceKind};

# async fn run(account: fizzy_sdk::AccountClient, url: &str) -> Result<(), fizzy_sdk::Error> {
if let ResolvedUrl::Resource(found) = account.resolve_url(url, &[])? {
    if found.kind == ResourceKind::Card {
        let number = found.param("cardNumber").and_then(|v| v.as_i64()).unwrap_or_default();
        let card = account.cards().get(number).await?;
        // A "#comment_<id>" link names the comment the page was scrolled to.
        if let Some(comment_id) = &found.anchor {
            let comment = account.comments().get(number, comment_id).await?;
            # let _ = comment;
        }
        # let _ = card;
    }
}
# Ok(())
# }
```

## Webhooks

Fizzy signs each delivery with HMAC-SHA256 over the raw body, hex-encoded, in the header
`fizzy_sdk::webhooks::SIGNATURE_HEADER`. Verify it in constant time before trusting a payload:

```rust
use fizzy_sdk::webhooks::{compute_signature, verify_signature};

let secret = "whsec_...";
let payload = br#"{"event":"card.created"}"#;
let signature = compute_signature(payload, secret);
assert!(verify_signature(payload, &signature, secret));
assert!(!verify_signature(payload, &signature, "another secret"));
```

## Develop

From the repository root:

```sh
make rs-generate      # regenerate src/generated and tests/generated_calls from openapi.json
make rs-check         # fmt, clippy, tests, docs, cargo deny, publish dry run
make rs-check-drift   # the generator's --check over both directories, plus the operationId census
make conformance-rust # the shared conformance fixtures, through this crate
```

`rust/rust-toolchain.toml` pins the toolchain the checks are run with. Generated code is never
edited by hand; change the model in `spec/` and regenerate every language.

## Versioning

The crate follows the repository's release: every Fizzy SDK ships the same version from one tag.
Before 1.0, a breaking change bumps the minor version and an additive one the patch, and
`cargo semver-checks` runs in CI once a published baseline exists. The MSRV is 1.88 and is
raised only when a dependency or feature needs it, as a minor release with a line in the
release notes.

## License

MIT. Copyright 37signals LLC.
