// Wire instants: the parsing lives in the model, not in a decoder strategy.
import Foundation

// MARK: - Instants

/// An instant (`format: date-time`) is a Foundation `Date` in every generated
/// response model. Fizzy sends RFC 3339 with milliseconds and `Z`
/// (`2025-12-05T19:36:35.401Z`); a numeric offset (`+05:30`) and a missing or
/// longer fraction decode too. A `Date` holds a millisecond exactly enough to
/// write it back, so nothing a model keeps needs the wire string.
///
/// The models decode and encode their instants through these helpers, in their
/// own `init(from:)` and `encode(to:)`: a decoder's `dateDecodingStrategy` and
/// an encoder's `dateEncodingStrategy` are never consulted, so a consumer that
/// re-decodes cached models with its own `JSONDecoder` reads the same instants.
/// Foundation's `ISO8601DateFormatter` (which accepts a fraction or its
/// absence, never both) is not involved.
///
/// Ported from basecamp-sdk's `WireDates.swift`, instants only: Fizzy renders
/// no calendar date and no date-or-instant field, so `CalendarDate` and
/// `FlexibleTime` are not here (the generator refuses `format: date` and
/// `x-fizzy-date-or-date-time` until one is).
package enum WireInstant {
    /// Parses an RFC 3339 date-time; nil when it is not one.
    package static func parse(_ string: String) -> Date? { WireInstantMath.parseDateTime(string) }

    /// `YYYY-MM-DDTHH:MM:SS.sssZ`: the instant in UTC, rounded to the
    /// millisecond. Nil for an instant that has no such spelling: not finite, or
    /// outside years 0000...9999.
    package static func format(_ date: Date) -> String? {
        let millis = (date.timeIntervalSince1970 * 1000).rounded()
        guard millis.isFinite, millis >= minMillis, millis <= maxMillis else { return nil }
        return WireInstantMath.formatUTC(millis: Int(millis))
    }

    /// 0000-01-01T00:00:00.000Z and 9999-12-31T23:59:59.999Z, in milliseconds since 1970.
    static let minMillis = Double(WireInstantMath.days(year: 0, month: 1, day: 1)) * 86_400_000
    static let maxMillis = Double(WireInstantMath.days(year: 10_000, month: 1, day: 1)) * 86_400_000 - 1
}

extension KeyedDecodingContainer {
    /// A required, non-null instant.
    package func decodeWireInstant(forKey key: Key) throws -> Date {
        try instant(from: decode(String.self, forKey: key), forKey: key)
    }

    /// An optional instant: absent or `null` is nil.
    package func decodeWireInstantIfPresent(forKey key: Key) throws -> Date? {
        try decodeIfPresent(String.self, forKey: key).map { try instant(from: $0, forKey: key) }
    }

    private func instant(from string: String, forKey key: Key) throws -> Date {
        guard let date = WireInstant.parse(string) else {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: self, debugDescription: "Expected an RFC 3339 date-time, got \"\(string)\"")
        }
        return date
    }
}

extension KeyedEncodingContainer {
    /// Writes the instant as `YYYY-MM-DDTHH:MM:SS.sssZ`.
    package mutating func encodeWireInstant(_ date: Date, forKey key: Key) throws {
        try encode(Self.wireString(date, forKey: key, codingPath: codingPath), forKey: key)
    }

    /// Writes the instant as `encodeWireInstant` does; omits the key for nil.
    package mutating func encodeWireInstantIfPresent(_ date: Date?, forKey key: Key) throws {
        guard let date else { return }
        try encode(Self.wireString(date, forKey: key, codingPath: codingPath), forKey: key)
    }

    private static func wireString(_ date: Date, forKey key: Key, codingPath: [any CodingKey]) throws -> String {
        guard let string = WireInstant.format(date) else {
            throw EncodingError.invalidValue(date, EncodingError.Context(
                codingPath: codingPath + [key],
                debugDescription: "\(date.timeIntervalSince1970)s since 1970 has no RFC 3339 spelling (years 0000-9999)"))
        }
        return string
    }
}

/// Integer calendar arithmetic, identical on Darwin and swift-corelibs: no
/// formatter, no `Calendar`, no time zone database.
enum WireInstantMath {
    static func isLeap(_ year: Int) -> Bool { year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) }

    static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 2: return isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    static func floorDiv(_ a: Int, _ b: Int) -> Int { a >= 0 ? a / b : -((-a + b - 1) / b) }

    /// Days since 1970-01-01 (H. Hinnant's days_from_civil).
    static func days(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = floorDiv(y, 400)
        let yoe = y - era * 400
        let mp = month > 2 ? month - 3 : month + 9
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    /// The inverse of `days(year:month:day:)`.
    static func civil(fromDays z0: Int) -> (Int, Int, Int) {
        let z = z0 + 719_468
        let era = floorDiv(z, 146_097)
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, d)
    }

    static func digits(_ bytes: [UInt8], _ start: Int, _ count: Int) -> Int? {
        guard start + count <= bytes.count else { return nil }
        var value = 0
        for b in bytes[start..<(start + count)] {
            guard b >= 0x30, b <= 0x39 else { return nil }
            value = value * 10 + Int(b - 0x30)
        }
        return value
    }

    static func pad(_ value: Int, _ width: Int) -> String {
        let s = String(value)
        return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
    }

    /// RFC 3339 `date-time`: `YYYY-MM-DD "T" HH:MM:SS [.frac] (Z | ±HH:MM)`,
    /// `T`/`Z` in either case. The date must be a real day of years 0000...9999.
    static func parseDateTime(_ string: String) -> Date? {
        let b = Array(string.utf8)
        guard b.count >= 20, b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-"),
              let year = digits(b, 0, 4), let month = digits(b, 5, 2), let day = digits(b, 8, 2),
              (1...12).contains(month), (1...daysInMonth(year: year, month: month)).contains(day) else { return nil }
        guard b[10] == UInt8(ascii: "T") || b[10] == UInt8(ascii: "t"),
              b[13] == UInt8(ascii: ":"), b[16] == UInt8(ascii: ":"),
              let hour = digits(b, 11, 2), let minute = digits(b, 14, 2), let second = digits(b, 17, 2),
              hour <= 23, minute <= 59, second <= 60 else { return nil }
        var i = 19
        var fraction = 0.0
        if b[i] == UInt8(ascii: ".") {
            let start = i + 1
            i = start
            while i < b.count, b[i] >= 0x30, b[i] <= 0x39 { i += 1 }
            guard i > start, let f = Double("0." + String(decoding: b[start..<i], as: UTF8.self)) else { return nil }
            fraction = f
        }
        guard i < b.count else { return nil }
        var offset = 0
        if b[i] == UInt8(ascii: "Z") || b[i] == UInt8(ascii: "z") {
            guard i + 1 == b.count else { return nil }
        } else if b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-") {
            guard i + 6 == b.count, b[i + 3] == UInt8(ascii: ":"),
                  let oh = digits(b, i + 1, 2), let om = digits(b, i + 4, 2), oh <= 23, om <= 59 else { return nil }
            offset = (oh * 3600 + om * 60) * (b[i] == UInt8(ascii: "-") ? -1 : 1)
        } else {
            return nil
        }
        let seconds = days(year: year, month: month, day: day) * 86_400
            + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }

    /// `YYYY-MM-DDTHH:MM:SS.sssZ` for milliseconds since 1970.
    static func formatUTC(millis: Int) -> String {
        let seconds = floorDiv(millis, 1000)
        let ms = millis - seconds * 1000
        let dayNumber = floorDiv(seconds, 86_400)
        let secondOfDay = seconds - dayNumber * 86_400
        let (y, m, d) = civil(fromDays: dayNumber)
        return pad(y, 4) + "-" + pad(m, 2) + "-" + pad(d, 2) + "T"
            + pad(secondOfDay / 3600, 2) + ":" + pad(secondOfDay % 3600 / 60, 2) + ":" + pad(secondOfDay % 60, 2)
            + "." + pad(ms, 3) + "Z"
    }
}
