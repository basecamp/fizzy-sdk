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

A credential the transport cannot send as a header value is refused before anything is sent. Ruby's Net::HTTP, Kotlin's Ktor and TypeScript's `Headers` each refuse such a value with an error that quotes it whole, so the SDK judges what the auth strategy writes first. Ruby refuses CR, LF or NUL, Kotlin any control character Ktor refuses, and TypeScript anything `Headers` refuses, a character above U+00FF included. The refusal is `auth_required` with the message "auth strategy set a header that is not a valid header value". It keeps no cause and has no HTTP status, so it is never taken for a 401 and refreshed. Only the strategy's header writes are judged: Kotlin's `BearerAuth` judges its own `Authorization` write alone, so a token provider's failure is classified as any other provider failure is; one that is Ktor's own header-value refusal, which quotes its value, is rebuilt with a fixed message and no cause before a hook or the error sees it. Rust's `BearerAuth` refuses a token that cannot be a header value the same way ("access token is not a valid header value"), and percent-encodes a session cookie. Go's `net/http` names only the header, and Swift's `URLSession` errors carry the URL alone.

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

## Webhook Signature Verification

Incoming webhook payloads can be verified using HMAC-SHA256 signatures. The SDK provides a verification function that:

- Computes HMAC-SHA256 over the raw request body using the shared secret
- Compares the computed signature against the `X-Webhook-Signature` header using constant-time comparison
- Rejects payloads with missing, malformed, or mismatched signatures

## Pagination Origin Enforcement

When following `Link` header URLs for pagination, the SDK validates that each URL shares the same origin (scheme, host, port) as the configured base URL. This prevents open-redirect attacks where a malicious server could direct the client to an attacker-controlled endpoint.

## Redirect Origin Enforcement

The SDK follows an HTTP redirect only while it stays on the configured base URL's origin (scheme, host, port), sending the same credentials on each hop it follows (Kotlin runs the auth strategy again for each hop; the others carry the first request's headers forward). A redirect whose `Location` leaves that origin is refused before anything is sent there, with a usage error naming only the target's origin (a redirect's path and query can be signed), and is not retried; so is one whose `Location` carries userinfo. Fizzy's API never redirects off its origin.

The origin includes the scheme, so a redirect from `https` down to `http` on the same host is refused the same way, on any hop, before a 307 or 308 could resend the body in plaintext. Go, TypeScript, Kotlin, Swift and Ruby refuse a `Location` that does not parse as a usage error that does not quote it; in Go, `net/http` would otherwise discard the 3xx and return an error quoting the whole header, so the SDK's transport refuses it first. Rust follows a same-origin redirect itself, but not one whose `Location` is not a URL: that 3xx is mapped as the status it is, and the SDK does not quote the header.

Refusing, rather than following with credentials stripped, is deliberate: each platform's redirect stack strips a fixed list of headers on a cross-origin hop (Go's `net/http` and undici strip `Authorization` and `Cookie`; `URLSession` and Ktor's `HttpRedirect` strip `Authorization` alone), so a `Cookie` from `CookieAuth`, or any header a custom auth strategy sets, would otherwise go with it.

- **Go** refuses the hop in the client's `CheckRedirect`.
- **TypeScript** sends every request with `redirect: "manual"` and follows same-origin hops itself, as the Fetch standard would (303, and 301/302 answering a POST, become GET). In a browser, where a manual redirect is opaque, any redirect is refused. A `fetch` passed per call to the raw `openapi-fetch` methods replaces the SDK's and is not covered.
- **Ruby** follows no redirect (Faraday's default stack); a cross-origin 3xx is refused rather than read as a response.
- **Swift**: `URLSessionTransport` hands a cross-origin redirect back unfollowed through a task-level delegate, and the client refuses it, as it does a cross-origin 3xx from any custom `Transport`. On Linux (FoundationNetworking), where `data(for:delegate:)` ignores the delegate for redirects, the transport sets the same delegate on each data task it creates, so `URLSession` refuses a cross-origin redirect there too; CI runs the Swift tests on macOS only. On both, the task delegate decides every redirect, so a caller's session delegate is not asked about one (`willPerformHTTPRedirection`).
- **Kotlin** turns Ktor's redirect following off, on a caller-supplied `HttpClient` too, and follows same-origin `GET`/`HEAD` hops itself as Ktor did. A caller's `HttpClient` that installs `HttpRedirect` explicitly is refused at construction, since that plugin would follow off the origin. An engine the caller configures to follow redirects itself (the Java engine's `followRedirects`, a preconfigured OkHttp client) acts below the SDK and is not covered; Ktor's engines follow none by default.
- **Rust** builds its client with no redirect policy and refuses a cross-origin hop in its own redirect loop.

A single-page read's continuation (see "Single-page reads" in the README) is checked at both ends: a `Link` off the request's origin is refused before it becomes a continuation, and a continuation passed back in must be an absolute URL on the configured base URL's origin, on the path the call's own path parameters build, or the read fails with a usage error before any request is sent. A persisted continuation is caller-held input, so it is never trusted to choose where credentials go.

## Concurrency Safety

Each language implementation provides concurrency-safe client instances:

- **Go**: The `Client` struct is safe for concurrent use. HTTP client and token state are protected appropriately.
- **TypeScript**: The client is safe for concurrent `async` usage within a single event loop. No shared mutable state between requests.
- **Ruby**: The client is thread-safe. Internal state is protected by a `Mutex` where needed.
- **Kotlin**: The client uses `ConcurrentHashMap` for JVM service caching via `getOrPut`. HTTP operations are coroutine-safe.
- **Swift**: The client uses `NSLock` to serialize service cache access and resilience state (circuit breaker, bulkhead, rate limiter, ETag cache). Fields guarded by locks are marked `nonisolated(unsafe)`.
- **Rust**: `Client` is `Clone + Send + Sync` and shares one connection pool and one set of hooks across clones. Resilience and cache state live behind `Mutex`es. The credential the client holds, and every generated response field that carries a secret — a session token, an access token's `token`, a webhook's `signing_secret` — is a `SensitiveString`: its `Debug` output is redacted, and the value is read only through `expose()`. `#![forbid(unsafe_code)]` holds for the whole crate.
