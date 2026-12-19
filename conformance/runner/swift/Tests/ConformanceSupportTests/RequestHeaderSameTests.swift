import Testing

@testable import ConformanceSupport

/// `requestHeaderSame`: both requests carry the header, and their equality
/// is what `expected` says. Each case would pass against a helper that
/// skipped one of those checks, so each pins one.
@Suite("Request header same")
struct RequestHeaderSameTests {
    let key = "Idempotency-Key"

    @Test("Equal values hold when expected the same")
    func equalValuesHoldWhenExpectedSame() {
        #expect(requestHeaderSameFailure(
            name: key, values: ["\"a\"", "\"b\"", "\"b\""], index: 1, otherIndex: 2, expected: true) == nil)
    }

    @Test("Different values fail when expected the same")
    func differentValuesFailWhenExpectedSame() {
        #expect(requestHeaderSameFailure(
            name: key, values: ["\"a\"", "\"b\""], index: 0, otherIndex: 1, expected: true) != nil)
    }

    @Test("Different values hold when expected to differ")
    func differentValuesHoldWhenExpectedDifferent() {
        #expect(requestHeaderSameFailure(
            name: key, values: ["\"a\"", "\"b\""], index: 0, otherIndex: 1, expected: false) == nil)
    }

    @Test("Equal values fail when expected to differ")
    func equalValuesFailWhenExpectedDifferent() {
        #expect(requestHeaderSameFailure(
            name: key, values: ["\"a\"", "\"a\""], index: 0, otherIndex: 1, expected: false) != nil)
    }

    @Test("A repeated header fails either way")
    func aRepeatedHeaderFailsEitherWay() {
        // Foundation joins a repeat with ", ": the same duplicate on both
        // requests must not pass as "the same key".
        for expected in [true, false] {
            #expect(requestHeaderSameFailure(
                name: key, values: ["\"a\", \"a\"", "\"a\", \"a\""], index: 0, otherIndex: 1, expected: expected) != nil)
            #expect(requestHeaderSameFailure(
                name: key, values: ["\"a\", \"b\"", "\"c\""], index: 0, otherIndex: 1, expected: expected) != nil)
        }
    }

    @Test("A missing header fails either way")
    func aMissingHeaderFailsEitherWay() {
        // Two absent headers are not "the same key", and an absent one is not
        // "a new key": a call that sent none must not pass either pin.
        for expected in [true, false] {
            #expect(requestHeaderSameFailure(
                name: key, values: [nil, nil], index: 0, otherIndex: 1, expected: expected) != nil)
            #expect(requestHeaderSameFailure(
                name: key, values: ["\"a\"", nil], index: 0, otherIndex: 1, expected: expected) != nil)
            #expect(requestHeaderSameFailure(
                name: key, values: ["", "\"a\""], index: 0, otherIndex: 1, expected: expected) != nil)
        }
    }

    @Test("An index past the requests, or below zero, fails")
    func outOfRangeIndexesFail() {
        #expect(requestHeaderSameFailure(
            name: key, values: ["\"a\"", "\"a\""], index: 0, otherIndex: 2, expected: true) != nil)
        #expect(requestHeaderSameFailure(
            name: key, values: ["\"a\"", "\"a\""], index: -1, otherIndex: 1, expected: true) != nil)
    }

    @Test("A missing otherIndex or expected fails")
    func missingOtherIndexOrExpectedFails() {
        #expect(requestHeaderSameFailure(
            name: key, values: ["\"a\"", "\"a\""], index: 0, otherIndex: nil, expected: true) != nil)
        #expect(requestHeaderSameFailure(
            name: key, values: ["\"a\"", "\"a\""], index: 0, otherIndex: 1, expected: nil) != nil)
    }
}
