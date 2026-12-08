/// What a dispatch arm saw the SDK return, for a `responseBody` assertion.
///
/// Three states, not an optional: "this arm keeps no result" and "the SDK
/// returned no value" must never be the same thing, or every arm that captures
/// nothing would pass `responseBody: null`.
public enum CapturedResult<Value> {
    /// The arm keeps no result; any responseBody assertion fails on it.
    case notCaptured
    /// The SDK returned nil (an operation that may answer 204).
    case returnedNothing
    /// The decoded result.
    case value(Value)
}

/// Compares a `responseBody` assertion that names no `path` with the whole
/// result.
///
/// `expected` is `nil` when the assertion carries no `expected` key and
/// `.some(nil)` when it carries an explicit JSON `null`. The explicit null
/// passes only on `.returnedNothing`; a value passes only on a `.value`
/// `compare` accepts; `.notCaptured` and a missing `expected` always fail.
///
/// - Returns: A failure message, or nil when the result matches.
public func wholeResultMismatch<Value>(
    operation: String,
    expected: Value??,
    result: CapturedResult<Value>,
    compare: (Value, Value) -> String?,
    display: (Value) -> String
) -> String? {
    guard let expected else {
        return "responseBody: assertion has no expected value"
    }
    switch (expected, result) {
    case (_, .notCaptured):
        return "responseBody: no result captured from \(operation)"
    case (nil, .returnedNothing):
        return nil
    case (let expected?, .returnedNothing):
        return "Expected responseBody = \(display(expected)), but \(operation) returned no value"
    case (nil, .value(let actual)):
        return "Expected \(operation) to return no value, got \(display(actual))"
    case (let expected?, .value(let actual)):
        return compare(expected, actual)
    }
}

/// Compares one field of a recorded request body with a `requestBodyField`
/// assertion.
///
/// `actual` is nil when the body has no such key. Without `expectedValue`
/// only presence is checked; with it, the field must equal it, so a `false`
/// is satisfied by `false` alone, never by an absent field, null or `true`.
///
/// - Returns: A failure message, or nil when the field matches.
public func requestBodyFieldMismatch<Value: Equatable>(
    _ field: String,
    expectedValue: Value?,
    actual: Value?,
    keys: [String],
    display: (Value) -> String
) -> String? {
    guard let actual else {
        return "Expected field \"\(field)\" in request body, got keys \(keys.sorted())"
    }
    guard let expectedValue, actual != expectedValue else { return nil }
    return "Expected request body field \"\(field)\" = \(display(expectedValue)), got \(display(actual))"
}
