# Fizzy SDK Security

This document describes the security properties enforced across all Fizzy SDK language implementations.

## HTTPS Enforcement

All SDK clients reject `http://` base URLs by default. Only `https://` URLs are accepted for API communication. The exceptions are `localhost` (and `127.0.0.1`), which is permitted for local development and testing, and the development hosts a client is configured with (below). Swift's `FizzyConfig(allowInsecure: true)` turns the check off for every host; prefer `developmentHTTPHosts`, which names them.

### Development Hosts

A client may name **development hosts** that may use plain `http://` the way localhost may: Go `WithDevelopmentHTTPHosts(...)`, TypeScript `developmentHttpHosts`, Ruby `development_http_hosts`, Swift `FizzyConfig(developmentHTTPHosts:)`, Kotlin `developmentHttpHosts`, Rust `ClientBuilder::development_http_hosts`. It is for reaching a Fizzy on the LAN or a self-hosted development box (`http://fizzy.10.0.1.1.nip.io:3006`) from a device, the CLI or an MCP server, which no localhost form covers. It is the SDK's counterpart of the platform's own opt-in (App Transport Security's `NSExceptionDomains`, Android's `network_security_config` `cleartextTrafficPermitted`), and an app sets both, in development builds only.

- **Opt-in, code only.** Empty by default. Never read from an environment variable or a config file, so nothing outside the app's own code can open cleartext.
- **Exact host match.** Case-insensitive, against the host the URL parser yields (userinfo and port excluded). No wildcards and no suffix rule: listing `fizzy.10.0.1.1.nip.io` admits neither `storage.fizzy.10.0.1.1.nip.io` nor any other host. An entry carries no scheme, port, path or userinfo, any port on a listed host is accepted, and a malformed entry fails construction: a usage error in TypeScript, Ruby and Rust, an `IllegalArgumentException` in Kotlin, a precondition failure (a trap) in Swift's `FizzyConfig.init`, and a panic in Go, as for every configuration failure there.
- **HTTPS exemption only.** A listed host is excused from HTTPS wherever localhost is: the base URL, an absolute `http://` URL on the base URL's origin, a pagination link on that origin, the default executor's base URL, and the magic-link sign-in flow's base URL. It is never excused from an origin check: a pagination link, absolute URL, redirect or credential guard that requires the base origin still requires it, so a different listed host is cross-origin like any other and never receives the credential. Cross-origin redirects are still refused, and an `https` base never follows a link or redirect down to `http`. Where an SDK lets a localhost URL of any origin past an origin check, that latitude is localhost's alone.

The conformance cases tagged `development-hosts` in `conformance/tests/security.json` pin that a listed `http` host constructs and is used, that an unlisted `http` host still fails with `usage` when another is listed, that a subdomain of a listed host is not admitted, that a same-origin link on a listed host is followed, and that a link to a second listed host is rejected as cross-origin.

## Credential Protection

The SDK transmits credentials via the `Authorization` header using Bearer token authentication. Cookies received from the API are stored in-memory only and scoped to the configured base URL. Credentials are never written to disk, logged, or included in error messages.

A credential the transport cannot send as a header value is refused before anything is sent. Ruby's Net::HTTP, Kotlin's Ktor and TypeScript's `Headers` each refuse such a value with an error that quotes it whole, so the SDK judges what the auth strategy writes first. Ruby refuses CR, LF or NUL, Kotlin any control character Ktor refuses, and TypeScript anything `Headers` refuses, a character above U+00FF included. The refusal is `auth_required` with the message "auth strategy set a header that is not a valid header value". It keeps no cause and has no HTTP status, so it is never taken for a 401 and refreshed. Only the strategy's header writes are judged: Kotlin's `BearerAuth` judges its own `Authorization` write alone, so a token provider's failure is classified as any other provider failure is; one that is Ktor's own header-value refusal, which quotes its value, is rebuilt with a fixed message and no cause before a hook or the error sees it. Rust's `BearerAuth` refuses a token that cannot be a header value the same way ("access token is not a valid header value"). Rust and Kotlin percent-encode a `CookieAuth` session token (every byte but ASCII letters, digits and `-._~`), so a `;`, `=` or control character in it stays inside the one cookie rather than being refused or starting another. Go's `net/http` names only the header, and Swift's `URLSession` errors carry the URL alone.

## Response Size Limits

All HTTP responses are subject to a maximum body size (`MAX_RESPONSE_BODY_BYTES`). Responses exceeding this limit are rejected before full consumption to prevent memory exhaustion attacks. The default limit is generous enough for normal API usage but prevents unbounded allocation.

## Retry Semantics

Retry behavior varies by SDK and is driven by a per-operation behavior model generated from the Smithy spec. The general policy:

- **Non-idempotent operations** (e.g., `CreateCard`, `CreateBoard`) have `maxAttempts: 1` — they are never retried, preventing duplicate side effects.
- **Idempotent operations** (reads plus `PUT`, `PATCH`, `DELETE`, and select `POST` actions like `CloseCard`, `GoldCard`) may retry up to 3 times on `429`, `500`, and `503` responses.
- **Go** retries all methods except `POST` by default. Operations with `retry_on: null` in the behavior model can opt out via `WithNoRetry(ctx)`.
- **Ruby** retries all methods except `POST` by default. Operations with `retry_on: null` can opt out via `retryable: false`.
- **Kotlin** retries `GET`, `PUT`, `PATCH`, `DELETE`, and `HEAD` by default, and can additionally retry `POST` when the operation's metadata marks it as idempotent.
- **TypeScript, Swift and Rust** use the full per-operation retry config from the behavior model. In Rust the policy travels with the operation onto every page of a paginated read, and raw calls opt out with `RequestOptions::no_retry` or in with `RequestOptions::idempotent`.

All retries use exponential backoff with jitter. The `Retry-After` header is respected when present on `429` responses.

## Header Redaction in Logs

When debug logging is enabled, the SDK redacts sensitive headers before output. The `Authorization` header value is replaced with `[REDACTED]`. Cookie values are similarly redacted. This prevents credential leakage through application logs.

## Bearer Members Render Redacted

A member whose `x-fizzy-sensitive` carries `bearer: true` (Smithy `@fizzySensitive(..., bearer: true)`) is a value whose holder can act with it: an access token's `token`, `SessionAuthorization.session_token`, `PendingAuthentication.pending_authentication_token`, the magic-link `code`, a webhook's `signing_secret`, a device's push `token` and a push subscription's `auth_key`. Wherever an SDK prints its own model and request types, such a member renders as `[REDACTED]`; its value, wire encoding and equality are unchanged, and an empty or absent value renders as itself. The generators key on the flag in `openapi.json`, never on a hand list (basecamp-sdk SPEC §9, basecamp-sdk#1234).

| SDK | Rendering |
|-----|-----------|
| Go | `Format` (every `fmt` verb) and `LogValue` (slog) on the generated types, and on `fizzy.Credentials`, `fizzy.StaticTokenProvider` and `*fizzy.MagicLinkFlow` |
| Kotlin | a `toString` override on the generated data classes, and on `MagicLinkFlow`'s `MagicLinkRequest` and `MagicLinkSession` |
| Swift | `description`, `debugDescription` and `Mirror` (`print`, interpolation, `dump`), and on `MagicLinkFlow` |
| Ruby | `inspect`, `to_s` and `pretty_print` on `Fizzy::Types`; `inspect` and `pretty_print` on `CookieAuth`, `BearerAuth`, `StaticTokenProvider`, `MagicLinkFlow` and `ExecutorRequest` (its credential headers) |
| Rust | `Debug` and `Display`: every `x-fizzy-sensitive` member is a `SensitiveString`, a set wider than the bearer one |
| TypeScript | operations answer plain objects; `BearerAuth`, `CookieAuth` and `MagicLinkFlow` hold their secret in a private field and render `[REDACTED]` through `util.inspect`, `toString` and `toJSON` |

A credential holder that is set but empty renders as itself in Go, Ruby, TypeScript and Swift's `MagicLinkFlow`. Not covered: Swift's `StaticTokenProvider`, and a `BearerAuth` or `CookieAuth` over it, print their token; they live in FizzySDKCore, whose size budget has no room for a rendering of their own. Kotlin's `StaticTokenProvider`, `BearerAuth`, `CookieAuth` and `MagicLinkFlow` keep their secret in private fields their default `toString` never prints.

Operations in Ruby answer Hashes and in TypeScript plain objects, which print every value. What every SDK holds instead is its own output: no logger hook line, and no rendering of a hook argument or of any error in its chain, carries a bearer member's value, on success or on a 422 whose raw body echoes one. Each SDK's sensitive-rendering test asserts it with canaries. So TypeScript's `FizzyError.body` and Swift's `FizzyError` keep a 422's text but leave it out of their printed forms. This is a promise about rendering, not retention: `error.body` and the members keep their values.

Not covered: an error's message and hint are the server's own words, taken from its validation messages and `error_description`, and print as the server wrote them. A server message that quoted a submitted secret would carry it; the SDK cannot tell which words of a message are a value, and redacting by matching the request's bearer values would mean holding every one of them for the life of each error.

Not covered: Go's `slog.JSONHandler` given a slice, map or struct of your own that holds one of these types. It encodes the container with `encoding/json`, the wire encoding, and never calls the elements' `LogValue`, so logging the list `Webhooks().List` returns prints each `signing_secret`. Log the elements one by one, or use `slog.TextHandler` or an `fmt` verb, which redact inside containers.

`UnregisterDevice` sends the push token as a path segment (`DELETE /{accountId}/devices/{deviceToken}`). The loggers the SDKs ship therefore never print a request path as sent: Go's `SlogHooks` and debug logger, TypeScript's `consoleHooks()` (and its OpenTelemetry span's `http.url`), Ruby's `LoggerHooks` and Kotlin's `consoleHooks()` print the origin and only those path segments that are literals of some route in the generated route table; every other segment prints as `*` (keeping a `.json` suffix), and the query and fragment are dropped, so the line reads `DELETE https://fizzy.do/*/devices/*`. Kotlin projects a URL inside a logged network error the same way. Go logs no error's text at all: an error's message can carry a credential in spellings the SDK cannot reliably find, so its loggers print the error's Go type, the SDK's kind for it (timeout, canceled, too large, redirect refused, http status), its SDK error code and its status, beside the projected URL. The error itself reaches the caller and the caller's hooks unchanged. Rust's `tracing` never records the URL, and Swift ships no logger.

Not covered: a hook of your own, handed the request URL (`RequestInfo.url` and its counterparts), gets the URL as sent, push token included. The flag marks members, not path labels.

## Webhook Signature Verification

Incoming webhook payloads can be verified using HMAC-SHA256 signatures. The SDK provides a verification function that:

- Computes HMAC-SHA256 over the raw request body using the shared secret
- Compares the computed signature against the `X-Webhook-Signature` header using constant-time comparison
- Rejects payloads with missing, malformed, or mismatched signatures

## Pagination Origin Enforcement

When following `Link` header URLs for pagination, the SDK validates that each URL shares the same origin (scheme, host, port) as the configured base URL. This prevents open-redirect attacks where a malicious server could direct the client to an attacker-controlled endpoint. The server chooses that URL, so a refusal never quotes its path or query: it names the origin only, or in Swift nothing of the URL (`conformance/tests/security.json` holds every SDK's page read to this).

## Redirect Origin Enforcement

The SDK follows an HTTP redirect only for a read (`GET` or `HEAD`), and only while it stays on the configured base URL's origin (scheme, host, port), sending the same credentials on each hop it follows (Kotlin runs the auth strategy again for each hop; the others carry the first request's headers forward). A redirect whose `Location` leaves that origin is refused before anything is sent there, with a usage error naming only the target's origin (a redirect's path and query can be signed), and is not retried; so is one whose `Location` carries userinfo. Fizzy's API never redirects off its origin.

**A redirect answering a write is never followed.** For any method but `GET` or `HEAD`, a same-origin 301, 302, 303, 307 or 308 is the call's answer: it surfaces as `api_error` carrying its HTTP status and request id (`X-Request-Id`), is sent once and never retried, whatever retry policy is configured, and nothing is sent to its `Location`. A redirected write is never the write the caller asked for: a 307 or 308 would resend the body to another resource, and a 301, 302 or 303 would turn it into a `GET` whose 200 reads as success though nothing was written. The usage refusals above come first, for every method. `conformance/tests/security.json` holds every SDK to this (a `PATCH` answered 302, a `POST` answered 307), as basecamp-sdk does (SPEC §13 "Redirect Handling", basecamp-sdk#1217).

The origin includes the scheme, so a redirect from `https` down to `http` on the same host is refused the same way, on any hop, before a 307 or 308 could resend the body in plaintext. Go, TypeScript, Kotlin, Swift and Ruby refuse a `Location` that does not parse as a usage error that does not quote it; in Go, `net/http` would otherwise discard the 3xx and return an error quoting the whole header, so the SDK's transport refuses it first. Rust follows a same-origin read's redirect itself, but not one whose `Location` is not a URL: that 3xx is mapped as the status it is, and the SDK does not quote the header.

Refusing, rather than following with credentials stripped, is deliberate: each platform's redirect stack strips a fixed list of headers on a cross-origin hop (Go's `net/http` and undici strip `Authorization` and `Cookie`; `URLSession` and Ktor's `HttpRedirect` strip `Authorization` alone), so a `Cookie` from `CookieAuth`, or any header a custom auth strategy sets, would otherwise go with it.

**Loopback requests.** A request the default executor is handed on a loopback URL (an app calling it directly, or the shipped executor conformance suite, whose server runs on `127.0.0.1`) may follow a read's redirect only on that same loopback origin. A hop to another port, from the base URL's origin to loopback, or from loopback on to the base URL's origin, is still refused: a chain that starts on loopback stays on its starting origin. Go, TypeScript, Ruby, Swift and Rust need this because their suites take an executor already built for the API's origin; Kotlin's suite builds the executor on the suite's own base URL and needs none.

- **Go** decides in the client's `CheckRedirect`, shared by the default stack and the default executor. A write's 3xx is handed back with `http.ErrUseLastResponse`; the body net/http reopened for a 307 or 308 is closed. `WithHTTPClient` supplies the transport and timeout of the client it is given, which is copied, not modified; a client with a `Jar` or a `CheckRedirect` is refused at construction with a usage error, since either would act on redirects and cookies beside the SDK's policy.
- **TypeScript** sends every request with `redirect: "manual"` and follows a read's same-origin hops itself. A write's 3xx is a non-retryable `api_error`. In a browser, where a manual redirect is opaque, a read's redirect is refused as a usage error and a write's is a non-retryable `api_error` with no status. A `fetch` passed per call to the raw `openapi-fetch` methods becomes the transport under the same policy: it is handed each request with `redirect: "manual"`, and the SDK follows or refuses the hop. A response such a `fetch` followed anyway (`response.redirected`, on another origin) is refused as a usage error naming only that origin; the hop has already been sent by then.
- **Ruby** follows no redirect (Faraday's default stack). A cross-origin 3xx is refused rather than read as a response; a write's same-origin 3xx is the `Fizzy::APIError` above, and `DefaultExecutor` returns it as its response. A `faraday:` hook (on `Client` or `MagicLinkFlow`) whose stack includes redirect-following middleware (`Faraday::FollowRedirects::Middleware`, `FaradayMiddleware::FollowRedirects`, or a subclass) is refused at construction. A response, or a Faraday error's response, whose final URL is on another origin than the request's is refused as a usage error naming that origin, before its status is mapped, so it is never refreshed, retried or taken as the answer; that check runs after the hop was sent, and sees only a follower that updates `env.url`. `storage_faraday:` carries no SDK credential and is not checked.
- **Swift**: `URLSessionTransport` hands a redirect back unfollowed through a task-level delegate when it leaves the origin or answers a write, and the client refuses the first and maps the second to `api_error`, as it does a 3xx from any custom `Transport`. A custom `Transport` that follows a redirect itself has sent the hop, with whatever its stack carries over, before the SDK sees the answer; the client (with `DefaultExecutor` and `MagicLinkFlow(transport:)`) refuses an answer whose URL is on another origin than the request's as a usage error that names no part of it, not retried and not cached. A custom `Transport` should hand redirects back unfollowed. On Linux (FoundationNetworking), where `data(for:delegate:)` ignores the delegate for redirects, the transport sets the same delegate on each data task it creates; CI runs the Swift tests on macOS only. On both, the task delegate decides every redirect, so a caller's session delegate is not asked about one (`willPerformHTTPRedirection`).
- **Kotlin** turns Ktor's redirect following off, on a caller-supplied `HttpClient` too, and follows same-origin `GET`/`HEAD` hops itself as Ktor did; a write's 3xx comes back unfollowed and the client throws `FizzyException.Api`. A caller's `HttpClient` that installs `HttpRedirect` explicitly is refused at construction, since that plugin would follow off the origin. An engine the caller configures to follow redirects itself (the Java engine's `followRedirects`, a preconfigured OkHttp client) acts below the SDK and is not covered; Ktor's engines follow none by default.
- **Rust** builds its client with no redirect policy and follows a read's same-origin hops in its own redirect loop, which refuses a cross-origin hop and returns a write's 3xx as the answer.

A single-page read's continuation (see "Single-page reads" in the README) is checked at both ends: a `Link` off the request's origin is refused before it becomes a continuation, and a continuation passed back in must be an absolute URL on the configured base URL's origin, on the path the call's own path parameters build, or the read fails with a usage error before any request is sent. A persisted continuation is caller-held input, so it is never trusted to choose where credentials go.

## Concurrency Safety

Each language implementation provides concurrency-safe client instances:

- **Go**: The `Client` struct is safe for concurrent use. HTTP client and token state are protected appropriately.
- **TypeScript**: The client is safe for concurrent `async` usage within a single event loop. No shared mutable state between requests.
- **Ruby**: The client is thread-safe. Internal state is protected by a `Mutex` where needed.
- **Kotlin**: The client uses `ConcurrentHashMap` for JVM service caching via `getOrPut`. HTTP operations are coroutine-safe.
- **Swift**: The client uses `NSLock` to serialize service cache access and resilience state (circuit breaker, bulkhead, rate limiter, ETag cache). Fields guarded by locks are marked `nonisolated(unsafe)`.
- **Rust**: `Client` is `Clone + Send + Sync` and shares one connection pool and one set of hooks across clones. Resilience and cache state live behind `Mutex`es. The credential the client holds, and every generated response field that carries a secret — a session token, an access token's `token`, a webhook's `signing_secret` — is a `SensitiveString`: its `Debug` output is redacted, and the value is read only through `expose()`. `#![forbid(unsafe_code)]` holds for the whole crate.
