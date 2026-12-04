/// Compares one page-read `responseMeta` value against its fixture.
///
/// `expected` is `nil` when the assertion carries no `expected` key and
/// `.some(nil)` when it carries an explicit JSON `null`. Only the explicit
/// null asserts an absent value (`next` on the last page, `totalCount`
/// with no header); a missing key is a malformed fixture, refused rather than
/// read as null, or a typo dropping `expected` would pass on every last page.
///
/// - Returns: A failure message, or nil when the value matches.
public func pageMetaMismatch<Value: Equatable>(
    _ field: String,
    expected: Value??,
    actual: Value?,
    display: (Value?) -> String
) -> String? {
    guard let expected else {
        return "responseMeta.\(field) assertion missing expected value (write null for an absent one)"
    }
    return actual == expected
        ? nil
        : "Expected meta.\(field) = \(display(expected)), got \(display(actual))"
}
