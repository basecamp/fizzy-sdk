import Testing

@testable import ConformanceSupport

/// responseBody without a path: only a result the SDK reported as absent
/// passes `expected: null`; an arm that captured nothing never passes.
@Suite("Whole-result responseBody")
struct WholeResultTests {
    private func check(_ expected: String??, _ result: CapturedResult<String>) -> String? {
        wholeResultMismatch(
            operation: "UpdateBoard", expected: expected, result: result,
            compare: { $0 == $1 ? nil : "Expected \($0), got \($1)" }, display: { $0 })
    }

    @Test("An explicit null passes only when the SDK returned no value")
    func explicitNull() {
        #expect(check(.some(nil), .returnedNothing) == nil)
        #expect(check(.some(nil), .value("board")) == "Expected UpdateBoard to return no value, got board")
    }

    @Test("An arm that captured nothing fails, whatever is expected")
    func notCaptured() {
        #expect(check(.some(nil), .notCaptured) == "responseBody: no result captured from UpdateBoard")
        #expect(check("board", .notCaptured) != nil)
    }

    @Test("A value passes only on a matching value")
    func value() {
        #expect(check("board", .value("board")) == nil)
        #expect(check("board", .value("other")) != nil)
        #expect(check("board", .returnedNothing) == "Expected responseBody = board, but UpdateBoard returned no value")
    }

    @Test("A missing expected is refused, even against no value")
    func missingExpected() {
        #expect(check(.none, .returnedNothing) != nil)
        #expect(check(.none, .value("board")) != nil)
    }
}

/// requestBodyField: presence alone without `value`; with it, exact equality.
@Suite("requestBodyField value")
struct RequestBodyFieldTests {
    private enum V: Equatable { case null, bool(Bool) }

    private func check(_ expected: V?, _ actual: V?) -> String? {
        requestBodyFieldMismatch("all_access", expectedValue: expected, actual: actual, keys: ["name"]) { "\($0)" }
    }

    @Test("Without a value, presence is enough and absence fails")
    func presence() {
        #expect(check(nil, .bool(true)) == nil)
        #expect(check(nil, .null) == nil)
        #expect(check(nil, nil) == "Expected field \"all_access\" in request body, got keys [\"name\"]")
    }

    @Test("A false value is met by false alone, not absent, null or true")
    func falseValue() {
        #expect(check(.bool(false), .bool(false)) == nil)
        #expect(check(.bool(false), nil) != nil)
        #expect(check(.bool(false), .null) != nil)
        #expect(check(.bool(false), .bool(true)) != nil)
    }
}
