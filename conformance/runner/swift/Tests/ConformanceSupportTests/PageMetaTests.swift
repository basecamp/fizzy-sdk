import Testing

@testable import ConformanceSupport

/// The page-read `responseMeta` comparison: a missing `expected` is refused,
/// only an explicit null matches an absent value.
@Suite("Page responseMeta")
struct PageMetaTests {
    private func check(_ expected: String??, _ actual: String?) -> String? {
        pageMetaMismatch("next", expected: expected, actual: actual) { $0 ?? "null" }
    }

    @Test("A missing expected is refused, even against an absent value")
    func missingExpectedFails() throws {
        let failure = try #require(check(.none, nil))
        #expect(failure.contains("missing expected"))
        #expect(check(.none, "x") != nil)
    }

    @Test("An explicit null matches only an absent value")
    func explicitNull() {
        #expect(check(.some(nil), nil) == nil)
        #expect(check(.some(nil), "x") == "Expected meta.next = null, got x")
    }

    @Test("A value matches only itself")
    func value() {
        #expect(check("x", "x") == nil)
        #expect(check("x", nil) == "Expected meta.next = x, got null")
        #expect(check("x", "y") != nil)
    }
}
