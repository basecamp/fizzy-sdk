/// `requestHeaderSame`: the header named `name` is on both the request at
/// `index` and the one at `otherIndex`, and `expected` says whether the two
/// values are equal. It pins a value the SDK minted, which no fixture can
/// spell: one `Idempotency-Key` on every attempt of a call, and a new one for
/// the next call.
///
/// `values` holds each recorded request's value for the header, nil where the
/// request did not carry it, in request order. Both indexes are zero-based
/// and must name a recorded request, as every other per-request index in this
/// runner does. A missing header on either side fails whatever `expected`
/// says, so two absent headers never compare equal, and an absent one never
/// counts as different. The header must be on each request exactly once:
/// Foundation joins a repeated header into one comma-separated value, so a
/// value holding a comma fails as a repeat, whatever `expected` says; the
/// minted values this pins contain no comma.
///
/// Returns nil when the assertion holds, else the failure message.
public func requestHeaderSameFailure(
    name: String, values: [String?], index: Int, otherIndex: Int?, expected: Bool?
) -> String? {
    guard let expected else {
        return "requestHeaderSame \(name): expected must be a boolean"
    }
    guard let otherIndex else {
        return "requestHeaderSame \(name): otherIndex is required"
    }
    for i in [index, otherIndex] where !(0..<values.count).contains(i) {
        return "requestHeaderSame \(name)[\(i)]: no request recorded at that index (\(values.count) requests)"
    }
    guard let a = values[index], !a.isEmpty else {
        return "requestHeaderSame: request \(index) carries no \(name)"
    }
    guard let b = values[otherIndex], !b.isEmpty else {
        return "requestHeaderSame: request \(otherIndex) carries no \(name)"
    }
    for (i, value) in [(index, a), (otherIndex, b)] where value.contains(",") {
        return "requestHeaderSame: \(name) on request \(i) is repeated (\"\(value)\")"
    }
    if (a == b) != expected {
        return expected
            ? "Expected \(name) on requests \(index) and \(otherIndex) to be the same, got \"\(a)\" and \"\(b)\""
            : "Expected \(name) on requests \(index) and \(otherIndex) to differ, both were \"\(a)\""
    }
    return nil
}
