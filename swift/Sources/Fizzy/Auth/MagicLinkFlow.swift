import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import FizzySDKCore

/// Signs in without a password: Fizzy emails a code, and the person types it back.
///
/// The two steps are one exchange as far as Fizzy is concerned. Creating the session answers a
/// pending authentication token and sets it as the `pending_authentication_token` cookie;
/// redeeming the code has to send that cookie back or the code is refused. The flow keeps the
/// token between the calls, sends it as an explicit `Cookie` header rather than leaving it to a
/// cookie store, and hands it out for a caller that finishes in another process — a CLI that
/// prompts for the code on its next run — through ``pendingToken`` and
/// ``resume(pendingToken:baseURL:userAgent:developmentHTTPHosts:transport:)``.
///
/// To sign in to a development or self-hosted Fizzy over plain HTTP on a LAN name, list its
/// host in `developmentHTTPHosts`, as for `FizzyConfig/developmentHTTPHosts`:
///
/// ```swift
/// #if DEBUG
/// let flow = MagicLinkFlow(
///     baseURL: "http://fizzy.10.0.1.1.nip.io:3006", userAgent: "my-app/1.0",
///     developmentHTTPHosts: ["fizzy.10.0.1.1.nip.io"])
/// #endif
/// ```
///
/// ```swift
/// let flow = MagicLinkFlow(userAgent: "my-app/1.0")
///
/// // Step 1: Fizzy emails a sign-in code.
/// try await flow.start(emailAddress: "user@example.com")
///
/// // Step 2: the person reads the code out of their email.
///
/// // Step 3: redeem it for a session token.
/// let session = try await flow.redeem(code: code)
/// let client = FizzyClient(auth: CookieAuth(sessionToken: session.sessionToken), userAgent: "my-app/1.0")
///
/// // A new account finishes signing up with a name.
/// if session.requiresSignupCompletion {
///     try await flow.completeSignup(fullName: "Jane Doe", sessionToken: session.sessionToken)
/// }
/// ```
///
/// Every request goes through the generated `SessionsService`, so its paths, bodies and answers
/// are the model's: `POST /session.json`, `POST /session/magic_link.json` and
/// `POST /signup/completion.json`.
public final class MagicLinkFlow: @unchecked Sendable {
    /// The cookie a pending sign-in is carried in between creating the session and redeeming the code.
    public static let pendingCookie = "pending_authentication_token"

    /// The configuration each request's client is built from: the base URL
    /// and the development hosts, validated once, when the flow is made.
    private let config: FizzyConfig
    private let userAgent: String
    private let transport: any Transport
    private let executor: (any RequestExecutor)?
    private let lock = NSLock()
    private var pending: String?

    /// Creates a MagicLinkFlow.
    ///
    /// - Parameters:
    ///   - baseURL: The Fizzy base URL (default: `https://app.fizzy.do`). It must use HTTPS, except on
    ///     localhost or a host named in `developmentHTTPHosts`.
    ///   - userAgent: Required User-Agent identifying your app.
    ///   - developmentHTTPHosts: Bare hosts that may use plain HTTP, as
    ///     `FizzyConfig/developmentHTTPHosts` (default: none): an HTTPS exemption only, matched
    ///     exactly. A malformed entry traps here.
    ///   - transport: Optional custom transport (for testing).
    public init(
        baseURL: String = FizzyConfig.defaultBaseURL,
        userAgent: String,
        developmentHTTPHosts: Set<String> = [],
        transport: (any Transport)? = nil
    ) {
        self.config = FizzyConfig(baseURL: baseURL, developmentHTTPHosts: developmentHTTPHosts)
        self.userAgent = userAgent
        self.transport = transport ?? URLSessionTransport()
        self.executor = nil
    }

    /// Creates a MagicLinkFlow whose requests go through `executor`, as a
    /// `FizzyClient(executor:…)`'s do.
    ///
    /// Signing in comes before authentication, so the flow carries none of the
    /// app's: each `ExecutorRequest` it sends is marked
    /// `ExecutorRequest/skipAuth`, and its only credential is the flow's own
    /// cookie in its `Cookie` header (none for `start(emailAddress:)`, the
    /// pending token for `redeem(code:)`, the session token for
    /// `completeSignup(fullName:sessionToken:)`), sent as given. A wrapped
    /// `DefaultExecutor` runs no auth strategy for them; an app executor
    /// that authenticates should do likewise.
    ///
    /// - Parameters:
    ///   - baseURL: The Fizzy base URL (default: `https://app.fizzy.do`). It must use HTTPS, except on
    ///     localhost or a host named in `developmentHTTPHosts`; each step throws
    ///     `FizzyError/usage(message:hint:)` otherwise.
    ///   - userAgent: Required User-Agent identifying your app.
    ///   - developmentHTTPHosts: Bare hosts that may use plain HTTP, as
    ///     `FizzyConfig/developmentHTTPHosts` (default: none). A wrapped `DefaultExecutor`
    ///     checks its own configuration, so list the host there too.
    ///   - executor: Sends each of the flow's requests.
    public init(
        baseURL: String = FizzyConfig.defaultBaseURL,
        userAgent: String,
        developmentHTTPHosts: Set<String> = [],
        executor: any RequestExecutor
    ) {
        self.config = FizzyConfig(baseURL: baseURL, developmentHTTPHosts: developmentHTTPHosts)
        self.userAgent = userAgent
        self.transport = ExecutorOwnsTransport()
        self.executor = executor
    }

    /// A flow that picks up where another left off, with the pending token that one handed out
    /// through ``pendingToken``.
    public static func resume(
        pendingToken: String,
        baseURL: String = FizzyConfig.defaultBaseURL,
        userAgent: String,
        developmentHTTPHosts: Set<String> = [],
        transport: (any Transport)? = nil
    ) -> MagicLinkFlow {
        let flow = MagicLinkFlow(
            baseURL: baseURL, userAgent: userAgent, developmentHTTPHosts: developmentHTTPHosts, transport: transport)
        flow.setPending(pendingToken)
        return flow
    }

    /// A flow on `executor` that picks up where another left off, with the
    /// pending token that one handed out through ``pendingToken``.
    public static func resume(
        pendingToken: String,
        baseURL: String = FizzyConfig.defaultBaseURL,
        userAgent: String,
        developmentHTTPHosts: Set<String> = [],
        executor: any RequestExecutor
    ) -> MagicLinkFlow {
        let flow = MagicLinkFlow(
            baseURL: baseURL, userAgent: userAgent, developmentHTTPHosts: developmentHTTPHosts, executor: executor)
        flow.setPending(pendingToken)
        return flow
    }

    /// The token a pending sign-in is waiting on, for a caller that finishes the flow in another
    /// process; nil before ``start(emailAddress:)``.
    public var pendingToken: String? {
        lock.withLock { pending }
    }

    /// Step 1: asks Fizzy to email a sign-in code to the address, and keeps the pending token the
    /// answer carries for ``redeem(code:)``.
    ///
    /// - Parameters:
    ///   - emailAddress: The address the code goes to.
    ///   - requestOptions: Per-call options for the `CreateSession` request.
    /// - Returns: The pending authentication Fizzy answered.
    @discardableResult
    public func start(
        emailAddress: String, requestOptions: RequestOptions = .init()
    ) async throws -> PendingAuthentication {
        let pendingAuthentication = try await sessions(auth: CookieHeaderAuth(cookie: nil))
            .create(req: CreateSessionRequest(emailAddress: emailAddress), requestOptions: requestOptions)
        setPending(pendingAuthentication.pendingAuthenticationToken)
        return pendingAuthentication
    }

    /// Step 3: sends the code back with the pending token, and answers the session Fizzy signed in.
    ///
    /// Without a pending token — no ``start(emailAddress:)`` before it, and none given to
    /// ``resume(pendingToken:baseURL:userAgent:developmentHTTPHosts:transport:)`` — there is nothing to redeem against,
    /// and it throws a usage error without sending anything.
    ///
    /// - Parameters:
    ///   - code: The code from the email.
    ///   - requestOptions: Per-call options for the `RedeemMagicLink` request.
    /// - Returns: The session token, for ``CookieAuth``, and whether signup is still to complete.
    public func redeem(code: String, requestOptions: RequestOptions = .init()) async throws -> SessionAuthorization {
        guard let pending = pendingToken else {
            throw FizzyError.usage(
                message: "No sign-in is pending",
                hint: "Call start(emailAddress:) first, or resume with the pending token")
        }
        let session = try await sessions(auth: CookieHeaderAuth(cookie: (Self.pendingCookie, pending)))
            .redeemMagicLink(req: RedeemMagicLinkRequest(code: code), requestOptions: requestOptions)
        // The sign-in redeemed is consumed; one a start(emailAddress:) began meanwhile is not.
        lock.withLock { if self.pending == pending { self.pending = nil } }
        return session
    }

    /// Completes signup for a new person after the code is redeemed. Only needed when
    /// ``SessionAuthorization/requiresSignupCompletion`` is true. Fizzy answers 201 with no body.
    ///
    /// - Parameters:
    ///   - fullName: The person's full name.
    ///   - sessionToken: The session token ``redeem(code:)`` answered.
    ///   - requestOptions: Per-call options for the `CompleteSignup` request.
    public func completeSignup(
        fullName: String, sessionToken: String, requestOptions: RequestOptions = .init()
    ) async throws {
        try await sessions(auth: CookieHeaderAuth(cookie: ("session_token", sessionToken)))
            .completeSignup(req: CompleteSignupRequest(fullName: fullName), requestOptions: requestOptions)
    }

    // MARK: - Private

    private func setPending(_ token: String) {
        lock.withLock { pending = token }
    }

    /// The sessions service of a client signed with `auth`, built for one request. It is made
    /// directly rather than through the client's service cache: a cached account holds the
    /// client that holds it, so a client per request would never be freed, and with it the
    /// cookie it signs with.
    private func sessions(auth: CookieHeaderAuth) throws -> SessionsService {
        let client: FizzyClient
        if let executor {
            client = try FizzyClient(
                executor: FlowExecutor(inner: executor, cookie: auth.cookie), userAgent: userAgent, config: config)
        } else {
            client = FizzyClient(auth: auth, userAgent: userAgent, config: config, transport: transport)
        }
        return SessionsService(accountClient: AccountClient(client: client))
    }
}

/// Each request the flow sends through an app executor: marked
/// `ExecutorRequest/skipAuth`, since the flow is pre-authentication, with the
/// flow's cookie, when it has one, as the `Cookie` header, encoded as
/// `CookieHeaderAuth` sends it.
private struct FlowExecutor: RequestExecutor {
    let inner: any RequestExecutor
    let cookie: (name: String, value: String)?

    var supportsUploadProgress: Bool { inner.supportsUploadProgress }

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let unauthenticated = request.skippingAuth()
        guard let cookie else { return try await inner.execute(unauthenticated) }
        return try await inner.execute(
            unauthenticated.settingHeader("Cookie", "\(cookie.name)=\(CookieHeaderAuth.encode(cookie.value))"))
    }
}

/// Sends one cookie, or none, as an explicit `Cookie` header, and keeps any cookie store out of
/// the request: what goes out is exactly what the flow decided, whatever a shared
/// `URLSession` has stored for the origin.
struct CookieHeaderAuth: AuthStrategy {
    let cookie: (name: String, value: String)?

    func authenticate(_ request: inout URLRequest) async throws {
        request.httpShouldHandleCookies = false
        if let cookie {
            request.setValue("\(cookie.name)=\(Self.encode(cookie.value))", forHTTPHeaderField: "Cookie")
        }
    }

    /// A cookie value escaped as Rack unescapes it: everything but ASCII letters, digits and
    /// `-._~` is percent-encoded, so a `;` or `,` in a token cannot end the cookie early.
    static func encode(_ value: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

extension MagicLinkFlow: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The flow as its pending token alone, [REDACTED] when one is held
    /// (basecamp-sdk SPEC.md §9); ``pendingToken`` still answers it. The rest
    /// is configuration and a lock, which say nothing a caller can use.
    public var customMirror: Mirror {
        Mirror(self, children: ["pending": SensitiveRendering.child(pendingToken)], displayStyle: .class)
    }
    public var description: String { SensitiveRendering.describe("MagicLinkFlow", customMirror) }
    public var debugDescription: String { description }
}

/// The flow's cookie, held by the strategy and the executor wrapper that send
/// it, renders as its name with the value [REDACTED].
extension CookieHeaderAuth: CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: ["cookie": cookie.map { ($0.name, SensitiveRendering.child($0.value)) } as Any], displayStyle: .struct) }
}

extension FlowExecutor: CustomReflectable {
    var customMirror: Mirror {
        Mirror(self, children: ["inner": inner, "cookie": cookie.map { ($0.name, SensitiveRendering.child($0.value)) } as Any], displayStyle: .struct)
    }
}
