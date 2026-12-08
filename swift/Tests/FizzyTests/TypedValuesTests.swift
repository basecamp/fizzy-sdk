import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Fizzy
@testable import FizzySDKCore

// Typed values: the seven open enums and the instants decode themselves,
// whatever decoder a caller hands them to. Ported from basecamp-sdk's
// TypedValuesTests (instants and open enums only; Fizzy renders no calendar date).

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

/// 2022-10-28T08:23:58.169Z as seconds since 1970.
private let leto: Double = 1_666_945_438.169

private func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.0005 }

// MARK: - Open enums

/// Every open enum in the SDK, by its OpenAPI schema name.
private struct EnumProbe: Sendable {
    let allKnown: [String]
    /// Decodes a JSON string through the type and re-encodes it; returns the
    /// re-encoded raw string and whether the decoded value is known (`isKnown`
    /// and a member of `allKnown`).
    let roundTrip: @Sendable (String) throws -> (encoded: String, known: Bool)
    /// `isKnown` and `isUnknown` for a value built with `init(rawValue:)`.
    let introspect: @Sendable (String) -> (isKnown: Bool, isUnknown: Bool)
}

private func probe<E: Codable & RawRepresentable & Hashable & Sendable>(
    _: E.Type, allKnown: [E], isKnown: @escaping @Sendable (E) -> Bool, isUnknown: @escaping @Sendable (E) -> Bool
) -> EnumProbe where E.RawValue == String {
    EnumProbe(allKnown: allKnown.map(\.rawValue), roundTrip: { raw in
        let json = try JSONEncoder().encode([raw])
        let decoded = try JSONDecoder().decode([E].self, from: json)[0]
        let reencoded = try JSONDecoder().decode([String].self, from: JSONEncoder().encode([decoded]))[0]
        return (reencoded, isKnown(decoded) && allKnown.contains(decoded))
    }, introspect: { raw in
        let value = E(rawValue: raw)!
        return (isKnown(value), isUnknown(value))
    })
}

private let probes: [String: EnumProbe] = [
    "AccessTokenPermission": probe(AccessTokenPermission.self, allKnown: AccessTokenPermission.allKnown, isKnown: \.isKnown, isUnknown: \.isUnknown),
    "BoardInvolvement": probe(BoardInvolvement.self, allKnown: BoardInvolvement.allKnown, isKnown: \.isKnown, isUnknown: \.isUnknown),
    "BundleEmailFrequency": probe(BundleEmailFrequency.self, allKnown: BundleEmailFrequency.allKnown, isKnown: \.isKnown, isUnknown: \.isUnknown),
    "CardStatus": probe(CardStatus.self, allKnown: CardStatus.allKnown, isKnown: \.isKnown, isUnknown: \.isUnknown),
    "ExportStatus": probe(ExportStatus.self, allKnown: ExportStatus.allKnown, isKnown: \.isKnown, isUnknown: \.isUnknown),
    "UserRole": probe(UserRole.self, allKnown: UserRole.allKnown, isKnown: \.isKnown, isUnknown: \.isUnknown),
    "WebhookDeliveryState": probe(WebhookDeliveryState.self, allKnown: WebhookDeliveryState.allKnown, isKnown: \.isKnown, isUnknown: \.isUnknown),
]

/// openapi.json's component schemas, as the document writes them.
private func openAPISchemas() throws -> [String: Any] {
    let data = try Data(contentsOf: repoRoot.appendingPathComponent("openapi.json"))
    let spec = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let components = try #require(spec["components"] as? [String: Any])
    return try #require(components["schemas"] as? [String: Any])
}

/// Each open enum's known values, read from its anyOf wrapper's first branch
/// (the form openapi.json writes; the generator reads it through its collapse).
private func specEnums() throws -> [String: [String]] {
    var out: [String: [String]] = [:]
    for (name, value) in try openAPISchemas() {
        guard let schema = value as? [String: Any] else { continue }
        if schema["enum"] != nil { Issue.record("\(name): a bare enum, not an anyOf wrapper") }
        guard schema["x-fizzy-open-enum"] != nil else { continue }
        let anyOf = try #require(schema["anyOf"] as? [[String: Any]], "\(name)")
        out[name] = try #require(anyOf.first?["enum"] as? [String], "\(name)")
    }
    return out
}

@Suite("Open enums")
struct OpenEnumTests {
    /// The enum schemas in openapi.json are exactly the ones probed here, and each
    /// type's `allKnown` is its schema's list in order. A new enum fails this
    /// until it is added to `probes`.
    @Test func everyOpenAPIEnumIsAnOpenEnumListingEveryValue() throws {
        let enums = try specEnums()
        #expect(Set(enums.keys) == Set(probes.keys))
        for (name, values) in enums {
            #expect(probes[name]?.allKnown == values, "\(name)")
        }
    }

    /// Every value of every enum, driven by the spec's lists, decodes as known and
    /// re-encodes byte-identically.
    @Test func everyKnownValueDecodesKnownAndRoundTrips() throws {
        var checked = 0
        for (name, values) in try specEnums() {
            let probe = try #require(probes[name], "\(name)")
            for raw in values {
                #expect(probe.introspect(raw) == (true, false), "\(name).\(raw) introspects as unknown")
                let (encoded, known) = try probe.roundTrip(raw)
                #expect(known, "\(name).\(raw) decoded as unknown")
                #expect(encoded == raw, "\(name).\(raw)")
                checked += 1
            }
        }
        #expect(checked == 2 + 2 + 4 + 2 + 4 + 4 + 4)
    }

    @Test func unknownValueDecodesAndReencodesUnchanged() throws {
        for (name, probe) in probes {
            let (encoded, known) = try probe.roundTrip("incinerated::Value_9")
            #expect(!known, "\(name)")
            #expect(encoded == "incinerated::Value_9", "\(name)")
        }
        let status = try JSONDecoder().decode(CardStatus.self, from: Data(#""archived""#.utf8))
        #expect(status == CardStatus(rawValue: "archived"))
        #expect(status.rawValue == "archived")
        #expect(status.isUnknown)
        #expect(!status.isKnown)
        #expect(!CardStatus.allKnown.contains(status))
        #expect(String(decoding: try JSONEncoder().encode(status), as: UTF8.self) == #""archived""#)
    }

    /// A known value matches only itself: case-sensitive, no trimming.
    @Test func nearMissesOfKnownValuesStayUnknown() {
        #expect(CardStatus(rawValue: "Published").isUnknown)
        #expect(CardStatus(rawValue: " published").isUnknown)
        #expect(WebhookDeliveryState(rawValue: "in-progress").isUnknown)
        #expect(WebhookDeliveryState(rawValue: "inProgress").isUnknown)
        #expect(UserRole(rawValue: "").isUnknown)
        for (name, probe) in probes {
            #expect(probe.introspect("incinerated::Value_9") == (false, true), "\(name)")
        }
    }

    @Test func knownValuesMapToTheirNamedConstants() {
        #expect(WebhookDeliveryState(rawValue: "in_progress") == .inProgress)
        #expect(BundleEmailFrequency(rawValue: "every_few_hours") == .everyFewHours)
        #expect(BoardInvolvement(rawValue: "access_only") == .accessOnly)
        #expect(UserRole(rawValue: "owner") == .owner)
        #expect(BundleEmailFrequency.everyFewHours.rawValue == "every_few_hours")
        #expect(BoardInvolvement.accessOnly.description == "access_only")
    }

    /// A `switch` matches the constants by value; an unknown value falls to `default`.
    @Test func switchMatchesConstantsAndFallsToDefault() {
        func name(_ role: UserRole) -> String {
            switch role {
            case .owner: return "owner"
            case .admin: return "admin"
            default: return "other:" + role.rawValue
            }
        }
        #expect(name(UserRole(rawValue: "owner")) == "owner")
        #expect(name(.admin) == "admin")
        #expect(name(UserRole(rawValue: "guest")) == "other:guest")
    }

    /// A caller-built value spelling a known value is that value.
    @Test func rawValueSpellingAKnownValueEqualsAndHashesAsIt() {
        #expect(ExportStatus(rawValue: "completed") == .completed)
        #expect(!ExportStatus(rawValue: "completed").isUnknown)
        #expect(Set([ExportStatus(rawValue: "completed"), .completed]).count == 1)
        #expect(ExportStatus(rawValue: "x") != ExportStatus(rawValue: "y"))
    }

    /// Inside a model, through the SDK's decoder: an unknown status and role
    /// decode and keep their raw strings; re-encoding writes them back.
    @Test func unknownValuesDecodeInsideModels() throws {
        let json = Data("""
            {"id": "c1", "number": 7, "title": "Ship it", "status": "archived",
             "closed": false, "postponed": false, "golden": false, "has_attachments": false,
             "created_at": "2026-03-25T09:00:00.123+05:30", "url": "https://fizzy.do/999/cards/7",
             "creator": {"id": "u1", "name": "J", "role": "guest", "active": true,
                         "email_address": "j@example.com", "created_at": "2026-01-01T00:00:00Z",
                         "url": "https://fizzy.do/999/users/u1"}}
            """.utf8)
        let card = try BaseService.decoder.decode(Card.self, from: json)
        #expect(card.status.isUnknown)
        #expect(card.status.rawValue == "archived")
        #expect(card.creator?.role == UserRole(rawValue: "guest"))
        let out = try #require(JSONSerialization.jsonObject(with: BaseService.encoder.encode(card)) as? [String: Any])
        #expect(out["status"] as? String == "archived")
        #expect((out["creator"] as? [String: Any])?["role"] as? String == "guest")
    }

    /// Request-side inputs stay plain strings: the caller writes the value.
    @Test func requestInputsStayStrings() {
        let role: String = UpdateUserRoleRequest(role: "admin").role
        let frequency: String = UpdateNotificationSettingsRequest(bundleEmailFrequency: "monthly").bundleEmailFrequency
        #expect(role == "admin")
        #expect(frequency == "monthly")
    }
}

// MARK: - Instants

/// A model shaped the way the generator emits one with an instant member.
private struct WireInstantProbe: Codable {
    let at: Date
    init(at: Date) { self.at = at }
    init(from decoder: any Decoder) throws {
        at = try decoder.container(keyedBy: WireKey.self).decodeWireInstant(forKey: "at")
    }
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encodeWireInstant(at, forKey: "at")
    }

    struct IfPresent: Codable {
        let at: Date?
        init(from decoder: any Decoder) throws {
            at = try decoder.container(keyedBy: WireKey.self).decodeWireInstantIfPresent(forKey: "at")
        }
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: WireKey.self)
            try container.encodeWireInstantIfPresent(at, forKey: "at")
        }
    }
}

@Suite("Instants")
struct InstantTests {
    @Test func decodesWithAndWithoutFractionAndWithZOrOffset() throws {
        let cases: [(String, Double)] = [
            ("2022-10-28T08:23:58.169Z", leto),
            ("2022-10-28T13:53:58.169+05:30", leto),
            ("2022-10-28T03:23:58.169-05:00", leto),
            ("2022-10-28T08:23:58Z", 1_666_945_438),
            ("2022-10-28T08:23:58+00:00", 1_666_945_438),
            ("2022-10-28t08:23:58.169z", leto),
            ("2022-10-28T08:23:58.169000Z", leto),
            ("2022-10-28T08:23:58.1Z", 1_666_945_438.1),
            ("1969-12-31T23:59:59Z", -1),
            ("2024-02-29T00:00:00Z", 1_709_164_800),
        ]
        for (wire, seconds) in cases {
            let date = try #require(WireInstant.parse(wire), "\(wire)")
            #expect(near(date.timeIntervalSince1970, seconds), "\(wire)")
            #expect(WireInstant.format(date) == WireInstant.format(Date(timeIntervalSince1970: seconds)), "\(wire)")
        }
        #expect(WireInstant.format(WireInstant.parse("2022-10-28T13:53:58.169+05:30")!) == "2022-10-28T08:23:58.169Z")
        #expect(WireInstant.format(WireInstant.parse("2022-10-28T08:23:58Z")!) == "2022-10-28T08:23:58.000Z")
    }

    @Test func rejectsWhatIsNotRFC3339() {
        for bad in ["", "2022-10-28", "2022-10-28T08:23:58", "2022-10-28T08:23:58.Z", "2022-10-28 08:23:58Z",
                    "2022-10-28T24:00:00Z", "2022-02-30T08:23:58Z", "2023-02-29T00:00:00Z", "2022-13-01T00:00:00Z",
                    "2022-10-28T08:23:58+0530", "2022-10-28T08:23:58Zjunk", "1666945438"] {
            #expect(WireInstant.parse(bad) == nil, "\(bad)")
        }
    }

    /// Every millisecond of a second, at epochs from year 0001 to 9999, parses and
    /// formats back to the identical string, also through a model's coding under
    /// a hostile coder strategy.
    @Test func everyMillisecondRoundTripsExactlyThroughDate() throws {
        let seconds = ["0001-01-01T00:00:00", "1969-12-31T23:59:59", "1970-01-01T00:00:00", "2001-01-01T00:00:00",
                       "2022-10-28T08:23:58", "2038-01-19T03:14:07", "9999-12-31T23:59:59"]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var checked = 0
        for second in seconds {
            for ms in 0..<1000 {
                let wire = second + "." + String(format: "%03d", ms) + "Z"
                let date = try #require(WireInstant.parse(wire), "\(wire)")
                #expect(WireInstant.format(date) == wire)
                let model = try decoder.decode(WireInstantProbe.self, from: Data(#"{"at":"\#(wire)"}"#.utf8))
                #expect(model.at == date, "\(wire)")
                checked += 1
            }
        }
        #expect(checked == 7000)
        #expect(WireInstant.format(Date(timeIntervalSince1970: leto)) == "2022-10-28T08:23:58.169Z")
        #expect(WireInstant.format(Date(timeIntervalSince1970: -0.5)) == "1969-12-31T23:59:59.500Z")
        #expect(WireInstant.format(Date(timeIntervalSince1970: -0.001)) == "1969-12-31T23:59:59.999Z")
        // Sub-millisecond is rounded to the nearest millisecond, carrying into the second.
        #expect(WireInstant.format(Date(timeIntervalSince1970: 0.9996)) == "1970-01-01T00:00:01.000Z")
        #expect(WireInstant.format(WireInstant.parse("2022-10-28T08:23:58.169499Z")!) == "2022-10-28T08:23:58.169Z")
    }

    /// An instant with no RFC 3339 spelling fails the encode; it never traps.
    @Test func unspellableInstantThrowsOnEncode() {
        #expect(WireInstant.format(Date(timeIntervalSince1970: .nan)) == nil)
        #expect(WireInstant.format(.distantFuture.addingTimeInterval(1e12)) == nil)
        #expect(WireInstant.format(Date(timeIntervalSince1970: -62_167_219_200.001)) == nil)
        #expect(WireInstant.format(Date(timeIntervalSince1970: -62_167_219_200)) == "0000-01-01T00:00:00.000Z")
        #expect(WireInstant.format(Date(timeIntervalSince1970: 253_402_300_799.999)) == "9999-12-31T23:59:59.999Z")
        #expect(WireInstant.format(Date(timeIntervalSince1970: 253_402_300_800)) == nil)
        for bad in [Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: 1e15)] {
            #expect(throws: EncodingError.self) { try JSONEncoder().encode(WireInstantProbe(at: bad)) }
        }
    }

    /// The two member shapes the generator emits: required, and optional (absent
    /// or null is nil; nil is omitted on encode).
    @Test func memberShapes() throws {
        let decoder = JSONDecoder()
        #expect(throws: DecodingError.self) { try decoder.decode(WireInstantProbe.self, from: Data(#"{}"#.utf8)) }
        #expect(throws: DecodingError.self) { try decoder.decode(WireInstantProbe.self, from: Data(#"{"at":null}"#.utf8)) }
        #expect(throws: DecodingError.self) { try decoder.decode(WireInstantProbe.self, from: Data(#"{"at":"2022-10-28"}"#.utf8)) }
        #expect(throws: DecodingError.self) { try decoder.decode(WireInstantProbe.self, from: Data(#"{"at":1666945438}"#.utf8)) }

        let absent = try decoder.decode(WireInstantProbe.IfPresent.self, from: Data(#"{}"#.utf8))
        #expect(absent.at == nil)
        #expect(try decoder.decode(WireInstantProbe.IfPresent.self, from: Data(#"{"at":null}"#.utf8)).at == nil)
        #expect(String(decoding: try JSONEncoder().encode(absent), as: UTF8.self) == #"{}"#)
        let present = try decoder.decode(WireInstantProbe.IfPresent.self, from: Data(#"{"at":"2022-10-28T13:53:58.169+05:30"}"#.utf8))
        #expect(String(decoding: try JSONEncoder().encode(present), as: UTF8.self) == #"{"at":"2022-10-28T08:23:58.169Z"}"#)
    }

    /// Every generated model with a `Date` member codes it itself: an explicit
    /// `init(from:)`, every instant through the wire-instant helpers, no `Date`
    /// handed to the coder, none nested in an array or map. The count is read
    /// from openapi.json: one model per schema with a `format: date-time` member.
    @Test func everyGeneratedModelWithAnInstantCodesItItself() throws {
        let models = repoRoot.appendingPathComponent("swift/Sources/Fizzy/Generated/Models")
        let files = try FileManager.default.contentsOfDirectory(atPath: models.path).filter { $0.hasSuffix(".swift") }
        var withInstants: Set<String> = []
        for name in files {
            let source = try String(contentsOf: models.appendingPathComponent(name), encoding: .utf8)
            let dateMembers = source.split(separator: "\n").compactMap { line -> String? in
                let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ")
                guard parts.count == 4, parts[0] == "public", parts[1] == "let" || parts[1] == "var",
                      parts[3] == "Date" || parts[3] == "Date?" else { return nil }
                return String(parts[2].dropLast())
            }
            #expect(!(source.contains("[Date") || source.contains(": Date]")), "\(name) nests a Date")
            guard !dateMembers.isEmpty else { continue }
            withInstants.insert(String(name.dropLast(".swift".count)))
            #expect(source.contains("public init(from decoder: any Decoder)"), "\(name)")
            #expect(!(source.contains("(Date.self") || source.contains("(Date?.self")), "\(name)")
            for member in dateMembers {
                #expect(source.contains("self.\(member) = try container.decodeWireInstant"), "\(name).\(member) decode")
                #expect(source.contains("try container.encodeWireInstant(self.\(member),")
                        || source.contains("try container.encodeWireInstantIfPresent(self.\(member),"), "\(name).\(member) encode")
            }
        }
        var specInstants: Set<String> = []
        // Request bodies keep string timestamps (the caller's spelling is sent as
        // written), so only response models are expected to code instants.
        for (name, value) in try openAPISchemas() where !name.hasSuffix("RequestContent") {
            let properties = (value as? [String: Any])?["properties"] as? [String: Any] ?? [:]
            if properties.values.contains(where: { ($0 as? [String: Any])?["format"] as? String == "date-time" }) {
                // Notification's Swift name is FizzyNotification (FizzyGenerator's
                // swiftRenames: Foundation has a Notification).
                specInstants.insert(name == "Notification" ? "FizzyNotification" : name)
            }
        }
        #expect(withInstants == specInstants)
        #expect(withInstants.count == 18)
    }

    /// Optional and absent: FizzyNotification.read_at is nil when absent or null.
    @Test func optionalInstantIsNilWhenAbsentOrNull() throws {
        let base = #""id":"n1","unread_count":0,"read":false,"created_at":"2026-01-01T00:00:00Z","source_type":"Card","url":"u","creator":{"id":"u1","name":"J","role":"member","active":true,"email_address":"e","created_at":"2026-01-01T00:00:00Z","url":"u"}"#
        #expect(try BaseService.decoder.decode(FizzyNotification.self, from: Data("{\(base)}".utf8)).readAt == nil)
        #expect(try BaseService.decoder.decode(FizzyNotification.self, from: Data("{\(base),\"read_at\":null}".utf8)).readAt == nil)
        let read = try BaseService.decoder.decode(FizzyNotification.self, from: Data("{\(base),\"read_at\":\"2026-01-02T03:04:05.678-01:00\"}".utf8))
        #expect(read.readAt.flatMap(WireInstant.format) == "2026-01-02T04:04:05.678Z")
    }

    // MARK: - Models under a consumer's decoder

    private let userJSON = Data("""
        {"id": "u1", "name": "Jason Fried", "role": "guest", "active": true,
         "email_address": "jason@example.com", "created_at": "2022-10-28T13:53:58.169+05:30",
         "url": "https://fizzy.do/999/users/u1"}
        """.utf8)

    /// The parsing lives in the models: a consumer's decoder with a hostile date
    /// strategy decodes the same values the SDK's own decoder does, and a
    /// consumer's encoder writes the wire strings back.
    @Test func modelsDecodeUnderAConsumersOwnDecoder() throws {
        let consumer = JSONDecoder()
        consumer.keyDecodingStrategy = .convertFromSnakeCase
        consumer.dateDecodingStrategy = .secondsSince1970
        let mine = try consumer.decode(User.self, from: userJSON)
        let sdks = try BaseService.decoder.decode(User.self, from: userJSON)
        #expect(mine.role == UserRole(rawValue: "guest"))
        #expect(mine.role.isUnknown)
        #expect(near(mine.createdAt.timeIntervalSince1970, leto))
        #expect(mine.createdAt == sdks.createdAt)

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .secondsSince1970
        let out = try #require(JSONSerialization.jsonObject(with: encoder.encode(mine)) as? [String: Any])
        #expect(out["role"] as? String == "guest")
        #expect(out["created_at"] as? String == "2022-10-28T08:23:58.169Z")
        let plain = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(mine)) as? [String: Any])
        #expect(plain["createdAt"] as? String == "2022-10-28T08:23:58.169Z")
    }

    /// A malformed instant in a response fails the read the SDK's normal way: the
    /// service call throws the decoder's `DecodingError`, naming the key.
    @Test func malformedInstantInAResponseFailsTheDecode() async throws {
        let transport = OneShotTransport(body: Data("""
            {"id": "u1", "name": "J", "role": "member", "active": true,
             "email_address": "j@example.com", "created_at": "2022-10-28",
             "url": "https://fizzy.do/999/users/u1"}
            """.utf8))
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider("test-token"), userAgent: "test/1.0",
            config: FizzyConfig(baseURL: "https://fizzy.do", enableRetry: false), transport: transport)
        do {
            _ = try await client.users.get(accountId: "999", userId: "u1")
            Issue.record("expected the decode to fail")
        } catch let DecodingError.dataCorrupted(context) {
            #expect(context.codingPath.map(\.stringValue) == ["createdAt"])
            #expect(context.debugDescription.contains("2022-10-28"))
        }
    }

    /// Request-side created_at stays the caller's string: no format on it.
    @Test func requestInstantsStayStrings() throws {
        let body = try #require(JSONSerialization.jsonObject(with: BaseService.encoder.encode(
            CreateCommentRequest(body: "b", createdAt: "2026-03-25T09:00:00+05:30"))) as? [String: Any])
        #expect(body["created_at"] as? String == "2026-03-25T09:00:00+05:30")
    }
}

/// Answers every request with one 200 JSON body.
private struct OneShotTransport: Transport {
    let body: Data
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        return (body, response)
    }
}
