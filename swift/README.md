# Fizzy Swift SDK

The `Fizzy` module: `FizzyClient`, its generated services, auth (bearer
token, cookie session, magic link), retry, the ETag cache, pagination and hooks.
The [repository README](../README.md) covers installation and a first call; this
file covers what is specific to Swift.

## Request options

Every generated operation, page sibling (`listPage` and friends) and
`MagicLinkFlow` step takes a trailing `requestOptions: RequestOptions = .init()`.
The empty default changes nothing: same requests, same headers.

```swift
enum Policy: RequestOptionKey { typealias Value = MyCachePolicy }

let boards = try await client.boards.list(
    accountId: "12345",
    requestOptions: RequestOptions(headers: ["X-Request-Tag": "sync"])
        .with(Policy.self, .cacheFirst))
```

The options reach your `Transport` on every request the call makes: each retry
attempt and every page a walk fetches.

```swift
final class MyTransport: Transport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) { … }

    func data(for request: URLRequest, requestOptions: RequestOptions) async throws -> (Data, URLResponse) {
        let policy = requestOptions[Policy.self]   // nil when the call set none
        …
    }
}
```

`data(for:requestOptions:)` has a default that forwards to `data(for:)`, so
an existing `Transport` keeps compiling and ignores the values.

- **Values** (`with(_:_:)`, the subscript, `value(for:)`) are keyed by
  `RequestOptionKey` types you declare. The SDK never reads them and never
  puts them on the wire; only your transport sees them.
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
- Neither headers nor `configure` cross an origin: `URLSessionTransport`
  never follows a redirect off the API origin, and the SDK refuses one a custom
  transport hands back.
- A same-origin redirect `URLSessionTransport` follows is sent like the first
  request: from the SDK's request, with your headers, then `configure` over
  the hop's own URL, so a header `configure` signs or derives from the URL is
  the hop's. The hop carries the SDK's body (a 303's GET goes without it),
  so a `configure` that rewrites the body rewrites it once per hop. A
  `configure` that changes a request's or a hop's origin or method, or puts
  a user or password in its URL, stops the call with `FizzyError.usage`,
  nothing more sent. A custom `Transport` that
  follows redirects itself gets none of this: it is handed the first request
  only.
