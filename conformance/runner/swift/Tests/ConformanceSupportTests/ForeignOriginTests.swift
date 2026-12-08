import Foundation
import Testing

@testable import ConformanceSupport

/// The `{{foreignOrigin}}` header token and the `foreignRequestCount` bound.
/// The redirect case only ever observes a resolved token and a zero count, so
/// the refusal and over-count branches are pinned here.
@Suite("Foreign origin")
struct ForeignOriginTests {
    @Test("The token resolves anywhere in a value")
    func resolvesAnywhere() throws {
        let origin = "https://foreign-origin.test"
        #expect(try resolveHeaderValue("{{foreignOrigin}}/collect?sig=1", header: "Location", foreignOrigin: origin)
            == "https://foreign-origin.test/collect?sig=1")
        #expect(try resolveHeaderValue("<{{foreignOrigin}}/a>; rel=\"next\"", header: "Link", foreignOrigin: origin)
            == "<https://foreign-origin.test/a>; rel=\"next\"")
        #expect(try resolveHeaderValue("no token", header: "X", foreignOrigin: origin) == "no token")
    }

    @Test("Any other token, whole or not, is a fixture error")
    func refusesStrayTokens() {
        for stray in ["{{foreignOrign}}/collect", "{{foreignOrigin}}/a {{httpdate+5s}}", "{{foreignOrigin"] {
            #expect(throws: UnrecognisedHeaderToken.self) {
                try resolveHeaderValue(stray, header: "Location", foreignOrigin: "https://foreign-origin.test")
            }
        }
    }

    @Test("Origins compare by scheme, host and effective port")
    func originComparison() {
        let api = URL(string: "https://fizzy.do/999/boards/1")!
        #expect(sameOrigin(api, URL(string: "https://FIZZY.do:443/x")!))
        #expect(!sameOrigin(api, URL(string: "http://fizzy.do/x")!))
        #expect(!sameOrigin(api, URL(string: "https://fizzy.do:444/x")!))
        #expect(!sameOrigin(api, URL(string: "https://foreign-origin.test/x")!))
    }

    @Test("Only the base host on another scheme or port goes unanswered")
    func baseHostOffOrigin() {
        let base = URL(string: "http://fizzy.10.0.1.1.nip.io:3006")!
        #expect(!isBaseHostOffOrigin(URL(string: "http://FIZZY.10.0.1.1.nip.io:3006/999/boards.json")!, base: base))
        #expect(isBaseHostOffOrigin(URL(string: "http://fizzy.10.0.1.1.nip.io/999/boards.json")!, base: base))
        #expect(isBaseHostOffOrigin(URL(string: "https://fizzy.10.0.1.1.nip.io:3006/999/boards.json")!, base: base))
        // Another listed host is answered (and counted), never left unanswered.
        #expect(!isBaseHostOffOrigin(URL(string: "http://storage.fizzy.10.0.1.1.nip.io:3006/x")!, base: base))
        #expect(!isBaseHostOffOrigin(URL(string: "https://foreign-origin.test/x")!, base: base))
    }

    @Test("Exact and upper-bound counts")
    func counts() {
        #expect(checkForeignRequestCount(0, .exactly(0)) == nil)
        #expect(checkForeignRequestCount(1, .exactly(0)) != nil)
        #expect(checkForeignRequestCount(0, .exactly(1)) != nil)
        #expect(checkForeignRequestCount(1, .atMost(1)) == nil)
        #expect(checkForeignRequestCount(2, .atMost(1)) != nil)
    }
}
