import Testing

@testable import ConformanceSupport

/// responseBody string assertions compare RFC 3339 date-times as instants
/// (conformance/schema.json, responseBody `path`). Ported from basecamp-sdk.
@Suite("responseBody instants")
struct InstantsTests {
    @Test("Equal instants in different spellings agree")
    func equalInstantsAgree() {
        #expect(sameRFC3339Instant("2024-01-20T15:30:00.000-06:00", "2024-01-20T21:30:00.000Z", side: .response) == true)
        #expect(sameRFC3339Instant("2024-01-20T15:30:00.000-06:00", "2024-01-20T21:30:00Z", side: .response) == true)
        #expect(sameRFC3339Instant("2022-10-28T13:53:58.169+05:30", "2022-10-28t08:23:58.169000z", side: .response) == true)
        #expect(sameRFC3339Instant("2026-03-25T09:00:00.123+05:30", "2026-03-25T03:30:00.123Z", side: .response) == true)
        #expect(sameRFC3339Instant("1969-12-31T23:59:59.999Z", "1970-01-01T00:00:00.000+00:01", side: .response) == false)
        #expect(sameRFC3339Instant("0001-01-01T00:00:00Z", "0001-01-01T00:00:00.000Z", side: .response) == true)
    }

    @Test("Different instants disagree: a dropped offset or fraction fails")
    func differentInstantsDisagree() {
        #expect(sameRFC3339Instant("2024-01-20T15:30:00.000-06:00", "2024-01-20T15:30:00.000Z", side: .response) == false)
        #expect(sameRFC3339Instant("2024-01-20T21:30:00.0001Z", "2024-01-20T21:30:00.0009Z", side: .response) == false)
        #expect(sameRFC3339Instant("2024-01-20T21:30:00.001Z", "2024-01-20T21:30:00Z", side: .response) == false)
    }

    @Test("Anything not a date-time on both sides falls back to strings")
    func nonInstantsFallBack() {
        for (e, a) in [("2024-01-20", "2024-01-20"), ("2024-01-20T21:30:00Z", "x"), ("active", "active"),
                       ("2024-01-20T21:30:00", "2024-01-20T21:30:00Z"), ("2024-02-30T00:00:00Z", "2024-03-01T00:00:00Z"),
                       ("2024-01-20T21:30:00.1234567891Z", "2024-01-20T21:30:00.123456789Z"),
                       ("2024-01-20T21:30:00+0600", "2024-01-20T15:30:00Z")] {
            #expect(sameRFC3339Instant(e, a, side: .response) == nil, "\(e) vs \(a)")
        }
    }

    @Test("Request fields are never compared as instants")
    func requestFieldsAreVerbatim() {
        for (e, a) in [("2026-06-05T06:00:00Z", "2026-06-05T01:00:00-05:00"),
                       ("2026-06-05T06:00:00Z", "2026-06-05T06:00:00.000Z"),
                       ("2026-06-05T06:00:00Z", "2026-06-05T06:00:00Z")] {
            #expect(sameRFC3339Instant(e, a, side: .request) == nil, "\(e) vs \(a)")
        }
    }

    @Test("A responseBody path splits on dots and refuses an empty segment")
    func pathSegments() {
        #expect(responseBodyPathSegments("status") == ["status"])
        #expect(responseBodyPathSegments("creator.role") == ["creator", "role"])
        #expect(responseBodyPathSegments("steps.0.title") == ["steps", "0", "title"])
        for bad in ["", ".", "a.", ".a", "a..b"] {
            #expect(responseBodyPathSegments(bad) == nil, "\(bad)")
        }
    }
}
