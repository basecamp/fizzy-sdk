import Testing

@testable import ConformanceSupport

/// The `headerAbsent` assertion. Every shipped fixture names a header and
/// passes, so the empty-name and out-of-range branches are pinned here.
@Suite("Header absent")
struct HeaderAbsentTests {
    static let sent: [[String: String]] = [["cache-control": "only-if-cached"]]
    static func header(_ index: Int, _ name: String) -> String? { sent[index][name.lowercased()] }

    @Test("A missing, empty or blank name fails, even against a request carrying the header meant")
    func refusesANamelessCheck() {
        for name in [nil, "", "  "] as [String?] {
            #expect(headerAbsentFailure(name: name, index: 0, requestCount: 1, header: Self.header)
                == "headerAbsent needs a header name in path")
        }
    }

    @Test("A header the request carried fails; one it didn't passes")
    func checksTheNamedHeader() {
        #expect(headerAbsentFailure(name: "Cache-Control", index: nil, requestCount: 1, header: Self.header)
            == "Expected no header Cache-Control on request 0, got \"only-if-cached\"")
        #expect(headerAbsentFailure(name: "If-None-Match", index: 0, requestCount: 1, header: Self.header) == nil)
    }

    @Test("An index outside the recorded requests fails")
    func refusesAMissingRequest() {
        for index in [-1, 1] {
            #expect(headerAbsentFailure(name: "Cache-Control", index: index, requestCount: 1, header: Self.header)
                == "headerAbsent Cache-Control: no request at index \(index) (1 recorded)")
        }
    }
}
