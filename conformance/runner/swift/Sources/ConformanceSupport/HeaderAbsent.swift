import Foundation

/// The `headerAbsent` assertion: the request at `index` (default 0) carried
/// no header named `name`, matched case-insensitively by `header`. A missing,
/// empty or blank name is a fixture error, not a pass: no request carries a
/// header with no name, so the check would succeed whatever was sent.
/// Returns the failure message, or nil when the assertion holds.
public func headerAbsentFailure(
    name: String?, index: Int?, requestCount: Int, header: (_ index: Int, _ name: String) -> String?
) -> String? {
    guard let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
        return "headerAbsent needs a header name in path"
    }
    let index = index ?? 0
    guard index >= 0, index < requestCount else {
        return "headerAbsent \(name): no request at index \(index) (\(requestCount) recorded)"
    }
    if let actual = header(index, name) {
        return "Expected no header \(name) on request \(index), got \"\(actual)\""
    }
    return nil
}
