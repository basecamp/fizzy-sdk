import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
@testable import FizzyGenerator
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted": a member whose
/// x-fizzy-sensitive carries bearer renders as [REDACTED] in print,
/// interpolation, String(reflecting:) and dump, however the value is reached,
/// and keeps its value everywhere else (ported from basecamp-sdk's
/// SensitiveRenderingTests).
@Suite("Bearer members render redacted")
struct SensitiveRenderingTests {
    static let secret = "canary-7f3a-bearer-secret"
    static let instant = Date(timeIntervalSince1970: 1_797_000_000)

    static var webhook: Webhook {
        Webhook(
            active: true, createdAt: instant, id: "w1", name: "Deploys", payloadUrl: "https://example.com/hook",
            signingSecret: secret, subscribedActions: ["card_published"], url: "https://app.fizzy.do/1/webhooks/w1")
    }

    static func accessToken(_ token: String?) throws -> AccessToken {
        let tokenField = token.map { #","token":"\#($0)""# } ?? ""
        let json = #"{"id":"t1","description":"CLI","permission":"write","created_at":"2026-12-11T00:00:00Z"\#(tokenField)}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(AccessToken.self, from: Data(json.utf8))
    }

    /// Every rendering a caller reaches for, of the value and nested in an
    /// array, an optional, a dictionary and a tuple.
    static func renderings<T>(_ value: T) -> [String: String] {
        var dumped = ""
        dump(value, to: &dumped)
        var dumpedNested = ""
        dump([value], to: &dumpedNested)
        let optional: T? = value
        return [
            "interpolation": "\(value)",
            "String(describing:)": String(describing: value),
            "String(reflecting:)": String(reflecting: value),
            "array": "\([value])",
            "optional": String(describing: optional),
            "dictionary": "\(["k": value])",
            "tuple": "\((value, 1))",
            "dump": dumped,
            "dump of an array": dumpedNested,
        ]
    }

    static func expectRedacts<T>(_ value: T, sourceLocation: SourceLocation = #_sourceLocation) {
        for (how, text) in renderings(value) {
            #expect(!text.contains(secret), "\(how) renders the secret: \(text)", sourceLocation: sourceLocation)
            #expect(text.contains("[REDACTED]"), "\(how) shows no [REDACTED]: \(text)", sourceLocation: sourceLocation)
        }
    }

    @Test("Every model with a bearer member renders it redacted, in every rendering")
    func everyBearerModelRedacts() throws {
        Self.expectRedacts(try Self.accessToken(Self.secret))
        Self.expectRedacts(PendingAuthentication(pendingAuthenticationToken: Self.secret))
        Self.expectRedacts(SessionAuthorization(requiresSignupCompletion: false, sessionToken: Self.secret))
        Self.expectRedacts(Self.webhook)
        Self.expectRedacts(RedeemMagicLinkRequest(code: Self.secret))
        Self.expectRedacts(RegisterDeviceRequest(name: "phone", platform: "apple", token: Self.secret))
        Self.expectRedacts(CreatePushSubscriptionRequest(authKey: Self.secret, endpoint: "https://push.example/e", p256dhKey: "p256"))
    }

    @Test("The rest of the model renders as Swift would")
    func theRestRendersAsSwiftWould() throws {
        #expect(
            String(describing: SessionAuthorization(requiresSignupCompletion: true, sessionToken: Self.secret))
                == "SessionAuthorization(requiresSignupCompletion: true, sessionToken: [REDACTED])")
        #expect(
            String(describing: RegisterDeviceRequest(name: "phone", platform: "apple", token: Self.secret))
                == #"RegisterDeviceRequest(name: Optional("phone"), platform: "apple", token: [REDACTED])"#)
        let hook = String(describing: Self.webhook)
        #expect(hook.hasPrefix(#"Webhook(active: true, createdAt: "#), "\(hook)")
        #expect(hook.contains(#"payloadUrl: "https://example.com/hook", signingSecret: [REDACTED], "#), "\(hook)")
        // AccessToken has a member named description, so it is not
        // CustomStringConvertible: print reads its debugDescription.
        let token = String(describing: try Self.accessToken(Self.secret))
        #expect(token.hasPrefix("AccessToken(createdAt: "), "\(token)")
        #expect(token.contains(#"description: "CLI", "#) && token.contains("token: Optional([REDACTED])"), "\(token)")
    }

    @Test("The value, its wire encoding and equality are unchanged")
    func theValueIsUnchanged() throws {
        let hook = Self.webhook
        #expect(hook.signingSecret == Self.secret)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let wire = String(decoding: try encoder.encode(hook), as: UTF8.self)
        #expect(wire.contains(Self.secret), "\(wire)")
        let body = String(decoding: try encoder.encode(RegisterDeviceRequest(platform: "apple", token: Self.secret)), as: UTF8.self)
        #expect(body.contains(Self.secret), "\(body)")
        #expect(try Self.accessToken(Self.secret).token == Self.secret)
    }

    @Test("An empty or absent bearer value renders as itself")
    func emptyOrAbsentRendersAsItself() throws {
        #expect(String(describing: try Self.accessToken(nil)).contains("token: nil"))
        #expect(String(describing: try Self.accessToken("")).contains(#"token: Optional("")"#))
        #expect(String(describing: RedeemMagicLinkRequest(code: "")) == #"RedeemMagicLinkRequest(code: "")"#)
    }

    /// Only bearer members redact: a model without one keeps Swift's own
    /// rendering.
    @Test("A model without a bearer member renders as Swift would")
    func nonBearerModelIsUntouched() {
        let request = CreateWebhookRequest(name: "Deploys", url: "https://example.com/hook")
        let text = String(describing: request)
        #expect(text.contains("https://example.com/hook"), "\(text)")
        #expect(!text.contains("[REDACTED]"), "\(text)")
        #expect(!((request as Any) is CustomReflectable))
    }

    /// Every model and request body in openapi.json with a bearer member
    /// renders it through SensitiveRendering. Read from the real spec, so a
    /// member marked tomorrow is held to it too.
    @Test("The generator renders every bearer member in openapi.json redacted")
    func everySpecBearerMemberRendersRedacted() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("openapi.json"))
        let spec = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let schemas = try #require((spec["components"] as? [String: Any])?["schemas"] as? [String: Any])
        var checked: [String] = []
        for (name, schema) in schemas {
            let properties = (schema as? [String: Any])?["properties"] as? [String: Any] ?? [:]
            // Read the flag here, not through the generator's isRedactedMember,
            // so a regression in that reader cannot remove its own expectation.
            let redacted = properties.filter {
                (($0.value as? [String: Any])?["x-fizzy-sensitive"] as? [String: Any])?["bearer"] as? Bool == true
            }.keys
            guard !redacted.isEmpty else { continue }
            let source = name.hasSuffix("RequestContent")
                ? emitRequestModel(schemaName: name, schemas: schemas)
                : emitEntityModel(schemaName: name, schemas: schemas)
            #expect(source.contains("CustomReflectable"), "\(name): no redacting rendering")
            for member in redacted {
                let camel = toCamelCase(member)
                #expect(
                    source.contains("\"\(camel)\": SensitiveRendering.child(\(camel)),"),
                    "\(name).\(member) does not render redacted:\n\(source)")
            }
            checked.append(name)
        }
        #expect(checked.count >= 7, "\(checked.sorted())")
        // A sensitive member that is not bearer (a user's email) does not redact.
        #expect(!emitEntityModel(schemaName: "User", schemas: schemas).contains("CustomReflectable"))
    }

    /// A 422's body can echo what was sent; every rendering of the error shows
    /// its size, and `body` keeps the text.
    @Test("A validation error renders its body as its size, and keeps it readable")
    func aValidationErrorWithholdsItsBodyInRenderings() {
        let body = #"{"error":"Validation failed","token":"\#(Self.secret)"}"#
        let error = FizzyError.validation(
            message: "Validation failed", httpStatus: 422, hint: nil, requestId: "req-1", body: body)
        var all = Self.renderings(error)
        all["localizedDescription"] = error.localizedDescription
        all["nested in network"] = String(reflecting: FizzyError.network(message: "wrapped", cause: error))
        for (how, text) in all {
            #expect(!text.contains(Self.secret), "\(how) renders the body: \(text)")
        }
        #expect(error.body == body)
        #expect(String(describing: error)
            == #"validation(message: "Validation failed", httpStatus: 422, hint: nil, requestId: Optional("req-1"), body: Optional(<\#(body.utf8.count) bytes withheld>))"#)
        #expect(String(reflecting: error).hasPrefix("FizzySDKCore.FizzyError.validation(message: "))
        #expect(String(describing: FizzyError.notFound(message: "gone", hint: nil, requestId: nil))
            == #"notFound(message: "gone", hint: nil, requestId: nil)"#)
    }

    // MARK: - Hooks

    /// Everything the SDK hands a hook, as a hook that logs it would render it.
    final class Recording: FizzyHooks, @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        var lines: [String] { lock.withLock { _lines } }
        private func add(_ line: String) { lock.withLock { _lines.append(line) } }
        func onOperationStart(_ info: OperationInfo) { add(String(reflecting: info)) }
        func onOperationEnd(_ info: OperationInfo, result: OperationResult) { add("\(String(reflecting: info)) \(String(reflecting: result))") }
        func onRequestStart(_ info: RequestInfo) { add(String(reflecting: info)) }
        func onRequestEnd(_ info: RequestInfo, result: RequestResult) { add("\(String(reflecting: info)) \(String(reflecting: result))") }
        func onRetry(_ info: RequestInfo, attempt: Int, error: any Error, delaySeconds: TimeInterval) { add("\(String(reflecting: info)) \(String(reflecting: error))") }
    }

    struct Answering: Transport {
        let status: Int
        let body: String
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            return (Data(body.utf8), response)
        }
    }

    static func client(_ status: Int, _ body: String, _ hooks: Recording) -> FizzyClient {
        FizzyClient(
            tokenProvider: StaticTokenProvider("token"), userAgent: "test/1.0",
            config: FizzyConfig(baseURL: "https://app.fizzy.do", enableRetry: false), hooks: hooks,
            transport: Answering(status: status, body: body))
    }

    @Test("Hooks never carry a bearer value, on success or on a 422 that echoes it")
    func hooksNeverCarryABearerValue() async throws {
        let secret = Self.secret
        // Success: the session token comes back in the response.
        let ok = Recording()
        let session = try await Self.client(200, #"{"session_token":"\#(secret)","requires_signup_completion":false}"#, ok)
            .sessions.redeemMagicLink(req: RedeemMagicLinkRequest(code: secret))
        #expect(session.sessionToken == secret)
        // Failure: a 422 whose body echoes the device token sent.
        let failed = Recording()
        await #expect {
            try await Self.client(422, #"{"error":"Validation failed","token":"\#(secret)"}"#, failed)
                .devices.register(accountId: "1", req: RegisterDeviceRequest(platform: "apple", token: secret))
        } throws: { error in
            (error as? FizzyError)?.httpStatusCode == 422
        }
        for (name, hooks) in [("success", ok), ("failure", failed)] {
            #expect(!hooks.lines.isEmpty, "\(name): no hook fired")
            for line in hooks.lines {
                #expect(!line.contains(secret), "\(name): a hook carries the secret: \(line)")
            }
        }
    }
}
