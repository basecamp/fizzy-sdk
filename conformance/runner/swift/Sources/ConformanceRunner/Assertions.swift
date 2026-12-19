import ConformanceSupport
import Fizzy
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Outcome of a single conformance test.
struct TestResult {
    let passed: Bool
    let message: String

    static func fail(_ message: String) -> TestResult {
        TestResult(passed: false, message: message)
    }

    static let pass = TestResult(passed: true, message: "All assertions passed")
}

/// Maps a FizzyError onto the conformance error-code vocabulary shared by
/// every runner (auth_required, not_found, ...).
func conformanceCode(_ error: FizzyError) -> String {
    switch error {
    case .auth: "auth_required"
    case .forbidden: "forbidden"
    case .notFound: "not_found"
    case .rateLimit: "rate_limit"
    case .validation: "validation"
    case .api: "api_error"
    case .network: "network"
    case .usage: "usage"
    case .ambiguous: "ambiguous"
    case .cacheMiss: "cache_miss"
    }
}

/// The requests one of a case's prior calls made (`priorCalls`): held to that
/// call's own method and path by the implicit invariants, where the case's own
/// requests are held to the case's.
struct PriorSpan {
    let call: TestCase
    let requests: Range<Int>
}

/// Assertions a Swift SDK cannot satisfy as the fixture spells them, by case
/// name and the assertion's type and path, each with the reason. Only the named assertion is skipped; the rest of the case runs.
///
/// Both stem from one fixed point: `FizzyError` is a closed public enum, so
/// it gains no case and no associated value. A lost response surfaces as
/// `FizzyError.network`, which is retryable by case and carries no
/// idempotency key; a caller who needs the key passes its own (README
/// "Idempotency keys"). basecamp-sdk's Swift runner skips the same two.
let swiftClosedErrorExclusions: [String: [(type: String, path: String, reason: String)]] = [
    "A create's lost response is not resent while support is unknown, and its one probe carries no key": [
        ("errorField", "retryable", "errorField retryable false: FizzyError.network is retryable by case (closed enum)"),
    ],
    "A lost response's error carries the key it sent": [
        ("errorField", "idempotencyKey", "errorField idempotencyKey: FizzyError carries no key (closed enum); the caller passes its own"),
    ],
]

/// Evaluates every assertion in the fixture against the recorded transport
/// traffic and dispatch outcome.
func evaluateAssertions(
    _ tc: TestCase,
    transport: ScriptedTransport,
    caughtError: FizzyError?,
    notConfirmed: NotConfirmedError? = nil,
    outcomeUnknown: OutcomeUnknownError? = nil,
    priorSpans: [PriorSpan] = [],
    httpStatus: Int?,
    dispatch: DispatchResult
) -> TestResult {
    let captured = transport.capturedRequests
    // A prior call's requests are held to that call's own method and path;
    // the case's own begin where the last one ended.
    let ownStart = priorSpans.last?.requests.upperBound ?? 0
    func priorCall(_ index: Int) -> TestCase? {
        priorSpans.first { $0.requests.contains(index) }?.call
    }
    // A request an explicit requestPath assertion pins (index default 0).
    let pinnedPaths = Set(tc.assertions.filter { $0.type == "requestPath" }.map { $0.index ?? 0 })
    // README "Idempotency keys": a keyed create's lost response may send one
    // GetMyIdentity, a GET of /my/identity.json. A case that pins that hop's
    // path with requestPath has named it; so has a POST case that scripts a
    // lost response (a networkError mock), the one thing that earns a probe,
    // since a create sends no other GET. A status never does, so a probe in
    // any other case still fails the invariants. requestCount and the case's
    // other assertions read every request either way.
    let probesFromAPost = tc.fixtureMethod.uppercased() == "POST" && tc.operation != "GetMyIdentity"
        && tc.responses.contains(where: \.isNetworkError)
    func isNamedProbe(_ i: Int) -> Bool {
        (pinnedPaths.contains(i) || (probesFromAPost && i >= ownStart))
            && captured[i].method == "GET" && captured[i].path == "/my/identity.json"
    }
    let exclusions = swiftClosedErrorExclusions[tc.name] ?? []
    let requestCount = captured.count
    // An upload's storage hop (UploadsUpload's PUT to the direct_upload.url
    // its create answered) is not the fixture's API operation: the implicit
    // METHOD and PATH invariants skip it. Every assertion still reads it.
    let storageHops: Set<Int> = tc.operation == "UploadsUpload"
        ? Set(captured.indices.filter { transport.isStorageHop(captured[$0]) })
        : []
    // headerPresent, headerValue and requestBodyField: the request at the
    // assertion's `index` when it names one, else the last request recorded.
    func indexedOrLast(_ assertion: Assertion) -> Picked {
        if let index = assertion.index {
            guard index >= 0, index < captured.count else {
                return .missing("no request at index \(index) (\(captured.count) recorded)")
            }
            return .found(captured[index])
        }
        guard let last = captured.last else { return .missing("no requests recorded") }
        return .found(last)
    }

    // A fixture that queues responses is testing a wire operation, so one must
    // have happened. Every invariant below is guarded on having captured a
    // request, so an operation short-circuited before the transport would slip
    // through all of them and pass on a bare noError assertion.
    //
    // An EMPTY queue is the deliberate no-request case: the HTTPS-enforcement
    // fixture makes no call at all, and says so with requestCount 0.
    //
    // A fixture that ASSERTS `requestCount: 0` says the same thing explicitly
    // about a queued response: the page-read refusals queue a page the SDK must
    // never fetch, and the exact count assertion below holds them to zero.
    let assertsNoRequest = tc.assertions.contains {
        $0.type == "requestCount" && $0.expected?.intValue == 0
    }
    if !tc.responses.isEmpty, captured.isEmpty, !assertsNoRequest {
        return .fail("fixture queues \(tc.responses.count) mock response(s) but the operation made no request — it never reached the transport")
    }

    // Requests that follow a rel="next" link are governed by the LINK
    // invariant below instead: they go where the previous response SAID to go.
    let linkFollowers: Set<Int> = Set(
        tc.responses.enumerated().compactMap { i, mock in
            mock.linkHeader.flatMap(nextLinkTarget) != nil ? i + 1 : nil
        }
    )

    // Implicit METHOD invariant: the scripted transport answers any verb, so a
    // wrong-verb request (a PATCH regressing to POST) would consume a queued
    // response silently. Every hop — retries repeat the verb and link
    // followers are GETs of a GET.
    let fixtureMethod = tc.fixtureMethod.uppercased()
    for (i, request) in captured.enumerated() where !storageHops.contains(i) && !isNamedProbe(i) {
        let method = priorCall(i)?.fixtureMethod.uppercased() ?? fixtureMethod
        if !method.isEmpty, request.method != method {
            return .fail("Expected request \(i) to use method \(method), got \(request.method)")
        }
    }
    for span in priorSpans where !span.call.fixturePath.isEmpty {
        let params = (span.call.pathParams ?? [:]).compactMapValues(\.wireString)
        switch renderFixturePath(span.call.fixturePath, params) {
        case .unsubstituted(let name):
            return .fail("prior call path \"\(span.call.fixturePath)\" has no usable pathParams entry for \"\(name)\"")
        case .rendered(let expected):
            for i in span.requests where !requestPathMatches(captured[i].path, fixturePath: expected) {
                return .fail("Expected prior call request \(i) at path \(expected), got \(captured[i].path)")
            }
        }
    }

    // Implicit PATH invariant, for the same reason: the transport answers any
    // URL, so an operation aimed at the wrong endpoint consumes the queued
    // responses and passes its retry, status and auth assertions against a
    // resource the fixture never named. Every non-follower hop; the explicit
    // requestPath assertion below then pins the first request exactly, .json
    // and all.
    if !tc.fixturePath.isEmpty, !captured.isEmpty {
        let params = (tc.pathParams ?? [:]).compactMapValues(\.wireString)
        switch renderFixturePath(tc.fixturePath, params) {
        case .unsubstituted(let name):
            return .fail("fixture path \"\(tc.fixturePath)\" has no usable pathParams entry for \"\(name)\"")
        case .rendered(let expected):
            for (i, request) in captured.enumerated()
            where i >= ownStart && !linkFollowers.contains(i) && !storageHops.contains(i) && !isNamedProbe(i) {
                if !requestPathMatches(request.path, fixturePath: expected) {
                    return .fail("Expected request \(i) at path \(expected), got \(request.path)")
                }
            }
        }
    }

    // Implicit LINK invariant: a response that advertises rel="next" says
    // exactly which URL to fetch, so the following request must be that URL —
    // query string included. Only constrains a hop that actually happened: a
    // walk stopped by a cap, or a link the SDK is meant to refuse
    // (cross-origin, protocol downgrade), simply has no following request.
    //
    // A relative target resolves against the request that CARRIED the link,
    // as the SDK resolves it against the previous response's URL. Resolving
    // against the follower would make a query-relative target such as
    // `<?page=2>` self-validating: a follower sent to the wrong endpoint
    // would supply its own path and satisfy the check.
    for (i, mock) in tc.responses.enumerated() where i + 1 < captured.count {
        guard let target = mock.linkHeader.flatMap(nextLinkTarget) else { continue }
        let follower = captured[i + 1]
        let resolved = URL(string: target, relativeTo: captured[i].request.url)
        let wanted = resolved.map(sentPathAndQuery) ?? target
        if follower.pathAndQuery != wanted {
            return .fail("Response \(i) advertised rel=\"next\" \(target), so request \(i + 1) must fetch \(wanted), got \(follower.pathAndQuery)")
        }
    }

    for assertion in tc.assertions {
        if exclusions.contains(where: { $0.type == assertion.type && $0.path == assertion.fieldPath }) {
            continue
        }
        switch assertion.type {
        case "requestCount":
            guard let expected = assertion.expected?.intValue.map(Int.init) else {
                return .fail("requestCount assertion missing expected value")
            }
            // Exact: a lower bound would make the cap assertions vacuous in the
            // direction that matters, passing an SDK that walked every page.
            if requestCount != expected {
                return .fail("Expected \(expected) requests, got \(requestCount)")
            }

        case "delayBetweenRequests":
            // Delegated to ConformanceSupport so the bounds branches are
            // unit-tested; `min` wins, `expected` is the older spelling.
            let minimum = assertion.min ?? assertion.expected?.intValue.map(Int.init)
            if let failure = checkDelayGaps(captured.map(\.monotonicMs), minDelayMs: minimum.map(Double.init)) {
                return .fail(failure)
            }

        case "statusCode":
            guard let expected = assertion.expected?.intValue.map(Int.init) else {
                return .fail("statusCode assertion missing expected value")
            }
            guard let actual = httpStatus else {
                return .fail("Expected status code \(expected), but got no response")
            }
            if actual != expected {
                return .fail("Expected status code \(expected), got \(actual)")
            }

        case "noError":
            if let caughtError {
                return .fail("Expected no error, got \(conformanceCode(caughtError)): \(caughtError.message)")
            }
            if let notConfirmed {
                return .fail("Expected no error, got not_confirmed: \(notConfirmed.description)")
            }
            if let outcomeUnknown {
                return .fail("Expected no error, got outcome_unknown: \(outcomeUnknown.description)")
            }

        case "errorCode":
            guard let expected = assertion.expected?.stringValue else {
                return .fail("errorCode assertion missing expected value")
            }
            if notConfirmed != nil || outcomeUnknown != nil {
                let actual = notConfirmed != nil ? "not_confirmed" : outcomeUnknown!.code
                if actual != expected {
                    return .fail("Expected error code \"\(expected)\", got \"\(actual)\"")
                }
                break
            }
            guard let caughtError else {
                return .fail("Expected error code \"\(expected)\", but got no error")
            }
            let actual = conformanceCode(caughtError)
            if actual != expected {
                return .fail("Expected error code \"\(expected)\", got \"\(actual)\"")
            }

        case "errorField":
            let fieldPath = assertion.fieldPath
            if notConfirmed != nil || outcomeUnknown != nil {
                if let failure = separateErrorFieldFailure(
                    fieldPath, assertion.expected, notConfirmed: notConfirmed, outcomeUnknown: outcomeUnknown) {
                    return .fail(failure)
                }
                break
            }
            guard let caughtError else {
                return .fail("Expected error field \(fieldPath), but got no error")
            }
            guard let expectedJSON = assertion.expected else {
                return .fail("errorField assertion missing expected value")
            }
            switch fieldPath {
            case "httpStatus":
                guard let expected = expectedJSON.intValue else {
                    return .fail("errorField httpStatus expects a number")
                }
                if caughtError.httpStatusCode.map(Int64.init) != expected {
                    return .fail("Expected error.httpStatus = \(expected), got \(caughtError.httpStatusCode.map(String.init) ?? "nil")")
                }
            case "retryable":
                guard let expected = expectedJSON.boolValue else {
                    return .fail("errorField retryable expects a boolean")
                }
                if caughtError.isRetryable != expected {
                    return .fail("Expected error.retryable = \(expected), got \(caughtError.isRetryable)")
                }
            case "requestId":
                guard let expected = expectedJSON.stringValue else {
                    return .fail("errorField requestId expects a string")
                }
                if caughtError.requestId != expected {
                    return .fail("Expected error.requestId = \"\(expected)\", got \(caughtError.requestId.map { "\"\($0)\"" } ?? "nil")")
                }
            case "idempotencyKey":
                // FizzyError is closed and carries no key: always absent.
                return .fail("Expected error.idempotencyKey = \(expectedJSON), but FizzyError carries no idempotency key")
            case "message":
                // The error's own message, exactly: errorMessage only checks containment.
                guard let expected = expectedJSON.stringValue else {
                    return .fail("errorField message expects a string")
                }
                if caughtError.message != expected {
                    return .fail("Expected error.message = \"\(expected)\", got \"\(caughtError.message)\"")
                }
            default:
                return .fail("Unknown error field: \(fieldPath)")
            }

        case "errorMessage":
            guard let expected = assertion.expected?.stringValue else {
                return .fail("errorMessage assertion missing expected value")
            }
            guard let actual = caughtError?.message ?? notConfirmed?.description ?? outcomeUnknown?.message else {
                return .fail("Expected error message containing \"\(expected)\", but got no error")
            }
            if !actual.contains(expected) {
                return .fail("Expected error message containing \"\(expected)\", got \"\(actual)\"")
            }

        case "requestMethod":
            // The method the request at `index` (default 0) was sent with.
            guard let expected = assertion.expected?.stringValue else {
                return .fail("requestMethod assertion missing expected value")
            }
            let index = assertion.index ?? 0
            guard index >= 0, index < captured.count else {
                return .fail("requestMethod: no request at index \(index) (\(captured.count) recorded)")
            }
            if captured[index].method != expected.uppercased() {
                return .fail("Expected request \(index) method \(expected), got \(captured[index].method)")
            }

        case "errorMessageAbsent":
            // The call raised an error, and nothing it renders (message, hint,
            // description, debug description) contains expected.
            guard let expected = assertion.expected?.stringValue, !expected.isEmpty else {
                return .fail("errorMessageAbsent assertion missing expected value")
            }
            guard let caughtError else {
                return .fail("Expected an error not rendering \"\(expected)\", but got no error")
            }
            let rendered = [
                caughtError.message, caughtError.hint ?? "", String(describing: caughtError),
                String(reflecting: caughtError), caughtError.localizedDescription,
            ]
            if let leak = rendered.first(where: { $0.contains(expected) }) {
                return .fail("Expected no error rendering to contain \"\(expected)\", got \"\(leak)\"")
            }

        case "headerPresent":
            let headerName = assertion.fieldPath
            let recorded: CapturedRequest
            switch indexedOrLast(assertion) {
            case .found(let request): recorded = request
            case .missing(let why): return .fail("headerPresent \(headerName): \(why)")
            }
            let actual = recorded.header(headerName)
            if actual == nil || actual?.isEmpty == true {
                return .fail("Expected header \(headerName) present on the request, but it was empty or missing")
            }

        case "headerValue", "headerInjected":
            let headerName = assertion.fieldPath
            guard let expected = assertion.expected?.stringValue else {
                return .fail("\(assertion.type) assertion missing expected value")
            }
            // The request at `index` when the fixture names one (a retry, a
            // walk's later page); otherwise the last request, as before.
            let recorded: CapturedRequest
            switch indexedOrLast(assertion) {
            case .found(let request): recorded = request
            case .missing(let why): return .fail("\(assertion.type) \(headerName): \(why)")
            }
            let actual = recorded.header(headerName)
            // Content-Type may carry a charset parameter.
            let matches: Bool = if headerName.lowercased() == "content-type" {
                actual?.lowercased().hasPrefix(expected.lowercased()) ?? false
            } else {
                actual == expected
            }
            if !matches {
                return .fail("Expected header \(headerName)=\"\(expected)\" on the request, got \(actual.map { "\"\($0)\"" } ?? "nil")")
            }

        case "requestHeaderSame":
            if let failure = requestHeaderSameFailure(
                name: assertion.fieldPath, values: captured.map { $0.header(assertion.fieldPath) },
                index: assertion.index ?? 0, otherIndex: assertion.otherIndex,
                expected: assertion.expected?.boolValue) {
                return .fail(failure)
            }

        case "headerAbsent":
            // The request at `index` (default 0) carried no such header,
            // its name matched case-insensitively; a nameless check fails.
            if let failure = headerAbsentFailure(
                name: assertion.fieldPath, index: assertion.index, requestCount: captured.count,
                header: { captured[$0].header($1) }) {
                return .fail(failure)
            }

        case "requestPath":
            // The request at `index` (default 0, the initial request — not a
            // retry or a followed link). Exact, .json and all — the implicit
            // invariant above already allowed the suffix on every hop; this is
            // the fixture pinning the spelling.
            guard let expected = assertion.expected?.stringValue else {
                return .fail("requestPath assertion missing expected value")
            }
            let index = assertion.index ?? 0
            guard index >= 0, index < captured.count else {
                return .fail("requestPath: no request at index \(index) (\(captured.count) recorded)")
            }
            let actual = captured[index].path
            if actual != expected {
                return .fail("Expected request \(index) path \"\(expected)\", got \"\(actual)\"")
            }

        case "requestQueryParam":
            // The request at `index` (default 0, the first request), as
            // requestPath reads it.
            let name = assertion.fieldPath
            let index = assertion.index ?? 0
            guard index >= 0, index < captured.count else {
                return .fail("requestQueryParam \(name): no request at index \(index) (\(captured.count) recorded)")
            }
            let actual = captured[index].queryItems.filter { $0.name == name }.map { $0.value ?? "" }
            if let expectedList = assertion.expected?.arrayValue {
                let expected = expectedList.compactMap(\.wireString)
                if actual != expected {
                    return .fail("Expected query param \(name) = \(expected), got \(actual)")
                }
            } else {
                guard let expected = assertion.expected?.wireString else {
                    return .fail("requestQueryParam assertion missing expected value")
                }
                if actual.first != expected {
                    return .fail("Expected query param \(name) = \"\(expected)\", got \(actual.first.map { "\"\($0)\"" } ?? "nil")")
                }
            }

        case "requestBodyField":
            guard let field = assertion.expected?.stringValue else {
                return .fail("requestBodyField assertion missing expected value")
            }
            // An explicit index reads exactly that request. Without one, the
            // last recorded request whose raw body is non-empty (a later
            // bodyless request, such as a retry's GET, doesn't hide it).
            let recorded: CapturedRequest
            if assertion.index != nil {
                switch indexedOrLast(assertion) {
                case .found(let request): recorded = request
                case .missing(let why): return .fail("requestBodyField \(field): \(why)")
                }
            } else {
                guard !captured.isEmpty else {
                    return .fail("requestBodyField \(field): no requests recorded")
                }
                guard let bodied = captured.last(where: { !($0.request.httpBody ?? Data()).isEmpty }) else {
                    return .fail("requestBodyField \(field): request has no JSON object body")
                }
                recorded = bodied
            }
            guard let body = recorded.bodyJSON?.objectValue else {
                return .fail("requestBodyField \(field): request has no JSON object body")
            }
            // With `value`, the field's JSON must equal it: false is false,
            // never absent, null or true. Without it, presence alone.
            if let failure = requestBodyFieldMismatch(
                field, expectedValue: assertion.value, actual: body[field], keys: Array(body.keys), display: \.display) {
                return .fail(failure)
            }

        case "urlOrigin" where tc.operation.hasSuffix("Page"):
            // A page read must fail, not hand out the cross-origin next link:
            // a silent stop after one request is exactly that bug.
            if assertion.expected?.stringValue == "rejected", caughtError == nil || requestCount > 1 {
                return .fail("Expected the page read to raise an error after <= 1 request, got \(caughtError.map { conformanceCode($0) } ?? "no error") after \(requestCount) requests")
            }

        case "urlOrigin":
            if assertion.expected?.stringValue == "rejected", requestCount > 1 {
                return .fail("Expected the Link to be rejected (1 request), but \(requestCount) requests were made")
            }

        case "foreignRequestCount":
            // The foreign origin's requests alone; requestCount and the request
            // assertions above read the API origin's. `expected` is exact, else
            // `max` bounds it; a bound that is not an integer, or none, is a
            // fixture error rather than a pass.
            let bound: ForeignRequestBound
            switch (assertion.expected, assertion.max) {
            case (.int(let expected)?, _):
                bound = .exactly(Int(expected))
            case (let expected?, _):
                return .fail("foreignRequestCount expected must be an integer, got \(expected.display)")
            case (nil, .int(let max)?):
                bound = .atMost(Int(max))
            case (nil, let max?):
                return .fail("foreignRequestCount max must be an integer, got \(max.display)")
            case (nil, nil):
                return .fail("foreignRequestCount needs an integer expected or max")
            }
            if let failure = checkForeignRequestCount(transport.foreignRequests.count, bound) {
                return .fail(failure)
            }

        case "responseMeta" where dispatch.page != nil:
            // A page read: every key reads the last Page, so an explicit null
            // (next, totalCount) is a value the page reported, never a field
            // the arm left unset. Only an explicit JSON null asserts absence;
            // a missing `expected` is refused (see pageMetaMismatch).
            let page = dispatch.page!
            let expected: JSON?? = assertion.expected.map { $0 == .null ? nil : $0 }
            let actual: JSON? = switch assertion.fieldPath {
            case "itemCount": .int(Int64(page.itemCount))
            case "hasNext": .bool(page.hasNext)
            case "next": page.next.map(JSON.string)
            case "totalCount": page.totalCount.map { .int(Int64($0)) }
            default: .string("\u{0}unknown")
            }
            if actual == .string("\u{0}unknown") {
                return .fail("Unknown page response meta field: \(assertion.fieldPath)")
            }
            if let failure = pageMetaMismatch(
                assertion.fieldPath, expected: expected, actual: actual, display: { $0?.display ?? "null" }
            ) {
                return .fail(failure)
            }

        case "responseMeta":
            let fieldPath = assertion.fieldPath
            guard fieldPath == "truncated" else {
                return .fail("Unknown response meta field: \(fieldPath)")
            }
            guard let expected = assertion.expected?.boolValue else {
                return .fail("responseMeta.truncated assertion needs a boolean expected value")
            }
            guard let actual = dispatch.truncated else {
                return .fail("responseMeta.truncated: the operation returned no list")
            }
            if actual != expected {
                return .fail("Expected meta.truncated = \(expected), got \(actual)")
            }

        case "responseBody" where !assertion.hasPath:
            // No path: the whole result. `expected: null` passes only when the
            // SDK returned no value (.returnedNothing); an arm that captured
            // nothing fails rather than reading as "no value".
            let expected: JSON?? = assertion.expected.map { $0 == .null ? nil : $0 }
            if let failure = wholeResultMismatch(
                operation: tc.operation, expected: expected, result: dispatch.result,
                compare: { compareResponseValue("responseBody", $0, $1) }, display: \.display) {
                return .fail(failure)
            }

        case "responseBody":
            // The field at `path` of the SDK's decoded result, re-serialized
            // (DispatchResult.body). Two RFC 3339 date-times compare as instants:
            // the SDK writes every instant in UTC with milliseconds, whatever
            // offset the fixture spelled it in.
            let path = assertion.fieldPath
            guard let segments = responseBodyPathSegments(path) else {
                return .fail("responseBody: path \"\(path)\" names no field")
            }
            let body: JSON
            switch dispatch.result {
            case .notCaptured:
                return .fail("responseBody.\(path): no result captured from \(tc.operation)")
            case .returnedNothing:
                return .fail("responseBody.\(path): \(tc.operation) returned no value")
            case .value(let value):
                body = value
            }
            guard let actual = jsonValue(body, at: segments) else {
                return .fail("responseBody.\(path): field not found in result \(body.display)")
            }
            guard let expected = assertion.expected else {
                return .fail("responseBody.\(path): assertion has no expected value")
            }
            if let failure = compareResponseValue("responseBody.\(path)", expected, actual) {
                return .fail(failure)
            }

        default:
            // The schema also names requestScheme. It has no observation this
            // runner records, and a pass on an assertion it cannot check is the
            // false green the suite exists to remove — so it fails here until a
            // fixture needs it and the observation is added, rather than being
            // skipped.
            return .fail("Unsupported assertion type: \(assertion.type)")
        }
    }

    return .pass
}

/// The value at `segments` inside `json`: an object key, or on an array a
/// decimal index. Nil when any step is missing.
private func jsonValue(_ json: JSON, at segments: [String]) -> JSON? {
    var current = json
    for segment in segments {
        switch current {
        case .object(let object):
            guard let next = object[segment] else { return nil }
            current = next
        case .array(let array):
            guard let index = Int(segment), array.indices.contains(index) else { return nil }
            current = array[index]
        default:
            return nil
        }
    }
    return current
}

/// Compares an expected fixture value with a decoded result's value, preserving
/// 64-bit integer precision; two RFC 3339 date-times compare as instants
/// (ConformanceSupport/Instants.swift). Nil means equal.
private func compareResponseValue(_ label: String, _ expected: JSON, _ actual: JSON) -> String? {
    if let e = expected.intValue, let a = actual.intValue {
        return e == a ? nil : "Expected \(label) = \(e), got \(a)"
    }
    if case .string(let e) = expected, case .string(let a) = actual, let same = sameRFC3339Instant(e, a, side: .response) {
        return same ? nil : "Expected \(label) = \(expected.display) (as an instant), got \(actual.display)"
    }
    return expected == actual ? nil : "Expected \(label) = \(expected.display), got \(actual.display)"
}

/// The request an assertion reads, or why there is none.
enum Picked {
    case found(CapturedRequest)
    case missing(String)
}

/// `errorField` against the two error types Swift keeps apart from the closed
/// `FizzyError`: a read the server did not confirm, and a keyed create's
/// refusal whose outcome is unknown. Nil when the field holds.
func separateErrorFieldFailure(
    _ fieldPath: String, _ expected: JSON?, notConfirmed: NotConfirmedError?, outcomeUnknown: OutcomeUnknownError?
) -> String? {
    guard let expected else { return "errorField assertion missing expected value" }
    let actual: JSON?
    switch fieldPath {
    case "httpStatus":
        actual = (notConfirmed?.httpStatus ?? outcomeUnknown?.httpStatus).map { .int(Int64($0)) }
    case "retryable":
        actual = .bool(notConfirmed?.isRetryable ?? outcomeUnknown?.isRetryable ?? true)
    case "idempotencyKey":
        actual = outcomeUnknown.map { .string($0.idempotencyKey) }
    case "requestId":
        actual = outcomeUnknown?.requestId.map(JSON.string)
    case "message":
        actual = (outcomeUnknown?.message ?? notConfirmed?.description).map(JSON.string)
    case "freshness":
        actual = notConfirmed.map { .string($0.freshness.rawValue) }
    default:
        return "Unknown error field: \(fieldPath)"
    }
    guard let actual else { return "Expected error.\(fieldPath) = \(expected), but the error has none" }
    let same: Bool = switch (expected, actual) {
    case (.int(let a), .int(let b)): a == b
    case (.bool(let a), .bool(let b)): a == b
    case (.string(let a), .string(let b)): a == b
    default: false
    }
    return same ? nil : "Expected error.\(fieldPath) = \(expected), got \(actual)"
}
