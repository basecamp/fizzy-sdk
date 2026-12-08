import Foundation
import Testing
import Fizzy

// Runs every case in conformance/vectors/url-resolution.json against
// AccountClient.resolveURL(_:origins:), through the public surface only.

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

/// A vector's param value: a JSON number for an integer label, a string for an id.
private enum VectorValue: Decodable {
    case int(Int)
    case string(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Int.self) {
            self = .int(n)
        } else {
            self = .string(try c.decode(String.self))
        }
    }
}

private struct VectorParam: Decodable {
    let name: String
    let value: VectorValue

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        name = try c.decode(String.self)
        value = try c.decode(VectorValue.self)
    }
}

private struct Vectors: Decodable {
    struct Defaults: Decodable {
        let base_url: String
        let account_id: String
    }

    struct Expect: Decodable {
        let outcome: String
        let account_id: String?
        let kind: String?
        let operation: String?
        let params: [VectorParam]?
        let anchor: String?
    }

    struct Case: Decodable {
        let name: String
        let url: String
        let base_url: String?
        let account_id: String?
        let origins: [String]?
        let expect: Expect
    }

    let defaults: Defaults
    let cases: [Case]
}

/// Checks one case; returns a description of every mismatch.
private func check(_ tc: Vectors.Case, _ defaults: Vectors.Defaults) -> [String] {
    let client = FizzyClient(
        accessToken: "test", userAgent: "fizzy-url-resolution-vectors/1",
        config: FizzyConfig(baseURL: tc.base_url ?? defaults.base_url))
    let account = client.forAccount(tc.account_id ?? defaults.account_id)
    let result: ResolvedURL
    do {
        result = try account.resolveURL(tc.url, origins: tc.origins ?? [])
    } catch let error as FizzyError {
        if tc.expect.outcome == "origins_error", case .usage = error { return [] }
        return ["unexpected error \(error)"]
    } catch {
        return ["unexpected error \(error)"]
    }
    let want = tc.expect
    switch result {
    case .resource(let ref):
        guard want.outcome == "resource" else { return ["got resource \(ref), want \(want.outcome)"] }
        var problems: [String] = []
        if ref.accountId != want.account_id { problems.append("account_id \(ref.accountId), want \(want.account_id ?? "nil")") }
        if ref.kind.rawValue != want.kind { problems.append("kind \(ref.kind.rawValue), want \(want.kind ?? "nil")") }
        if ref.operation != want.operation { problems.append("operation \(ref.operation), want \(want.operation ?? "nil")") }
        if ref.anchor != want.anchor { problems.append("anchor \(ref.anchor ?? "nil"), want \(want.anchor ?? "nil")") }
        let expected = (want.params ?? []).map { p -> ResourceParam.Value in
            switch p.value {
            case .int(let n): .int(n)
            case .string(let s): .id(s)
            }
        }
        let names = (want.params ?? []).map(\.name)
        if ref.params.map(\.name) != names || ref.params.map(\.value) != expected {
            problems.append("params \(ref.params), want \(zip(names, expected).map { "\($0)=\($1)" })")
        }
        return problems
    case .otherAccount(let id):
        return want.outcome == "other_account" && id == want.account_id ? [] : ["got other_account(\(id)), want \(want.outcome)/\(want.account_id ?? "nil")"]
    case .unrecognized(let id):
        return want.outcome == "unrecognized" && id == want.account_id ? [] : ["got unrecognized(\(id ?? "nil")), want \(want.outcome)/\(want.account_id ?? "nil")"]
    case .foreign:
        return want.outcome == "foreign" ? [] : ["got foreign, want \(want.outcome)"]
    case .invalid:
        return want.outcome == "invalid" ? [] : ["got invalid, want \(want.outcome)"]
    }
}

@Suite("URL resolution (conformance/vectors/url-resolution.json)")
struct URLResolutionVectorTests {
    @Test("every vector resolves as written")
    func everyVector() throws {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("conformance/vectors/url-resolution.json"))
        let vectors = try JSONDecoder().decode(Vectors.self, from: data)
        #expect(!vectors.cases.isEmpty, "the vector file has no cases")
        var failed = 0
        for tc in vectors.cases {
            let problems = check(tc, vectors.defaults)
            if !problems.isEmpty {
                failed += 1
                Issue.record("\(tc.name): \(problems.joined(separator: "; "))")
            }
        }
        print("url-resolution vectors: \(vectors.cases.count - failed) of \(vectors.cases.count) passed")
    }

    @Test("a resolved card's params feed the generated reads")
    func cardWithAnchor() throws {
        let account = FizzyClient(accessToken: "t", userAgent: "t/1").forAccount("1234567")
        let url = "https://app.fizzy.do/1234567/cards/42#comment_03f5v9zkft4hj9qq0lsn9ohcm"
        guard case .resource(let ref) = try account.resolveURL(url) else {
            Issue.record("not a resource")
            return
        }
        #expect(ref.kind == .card)
        #expect(ref.int("cardNumber") == 42)
        #expect(ref.id("cardNumber") == nil)
        #expect(ref.anchor == "03f5v9zkft4hj9qq0lsn9ohcm")
        #expect(account.accountId == "1234567")
    }
}
