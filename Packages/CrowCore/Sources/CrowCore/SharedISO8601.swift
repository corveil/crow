import Foundation

/// An `ISO8601DateFormatter` that is built once and safe to share.
///
/// Building an `ISO8601DateFormatter` costs about 100 times as much as using
/// one, and `list-sessions` formats a dozen or more dates per session on the
/// main actor, so its fields share these two instead of building their own.
///
/// The formatter sits behind a lock because the class isn't safe to use from
/// two threads at once: on Linux it makes its `CFDateFormatter` on first use
/// with no synchronization, and Foundation marks it not `Sendable` there. It is
/// never reachable from outside, so nobody can change its options either. The
/// text and the parsed dates are those of a formatter built for the call.
public final class SharedISO8601: @unchecked Sendable {
    /// Whole seconds: `2026-12-25T09:30:00Z`.
    public static let plain = SharedISO8601([.withInternetDateTime])
    /// Milliseconds: `2026-12-25T09:30:00.250Z`.
    public static let fractional = SharedISO8601([.withInternetDateTime, .withFractionalSeconds])

    private let lock = NSLock()
    private let formatter = ISO8601DateFormatter()
    private let hasFraction: Bool

    private init(_ options: ISO8601DateFormatter.Options) {
        formatter.formatOptions = options
        hasFraction = options.contains(.withFractionalSeconds)
    }

    /// `date` in UTC.
    public func string(from date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }

    /// The date `string` holds. Each formatter reads only its own shape:
    /// `plain` returns nil for fractional seconds and `fractional` for whole
    /// ones.
    ///
    /// Reading with the formatter costs about 60 us even when it is shared, so
    /// the two shapes `string(from:)` writes are read directly, in under 1 us.
    /// The formatter reads everything else, so what it accepts hasn't changed.
    public func date(from string: String) -> Date? {
        if let (date, fraction) = Self.writtenTime(string) { return fraction == hasFraction ? date : nil }
        lock.lock()
        defer { lock.unlock() }
        return formatter.date(from: string)
    }

    /// The date of a real UTC time written exactly `2026-12-25T09:30:00Z` or
    /// `2026-12-25T09:30:00.250Z`, and whether it has the fraction. Nil for
    /// anything else, including a leap second, hour 24, and a year before 1970.
    private static func writtenTime(_ string: String) -> (Date, fraction: Bool)? {
        var string = string
        return string.withUTF8 { b in
            guard b.count == 20 || b.count == 24, b[b.count - 1] == UInt8(ascii: "Z"),
                  b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-"), b[10] == UInt8(ascii: "T"),
                  b[13] == UInt8(ascii: ":"), b[16] == UInt8(ascii: ":"),
                  b.count == 20 || b[19] == UInt8(ascii: ".")
            else { return nil }
            func number(_ range: Range<Int>) -> Int? {
                var value = 0
                for i in range {
                    guard b[i] >= UInt8(ascii: "0"), b[i] <= UInt8(ascii: "9") else { return nil }
                    value = value * 10 + Int(b[i] - UInt8(ascii: "0"))
                }
                return value
            }
            guard let year = number(0..<4), year >= 1970,
                  let month = number(5..<7), (1...12).contains(month),
                  let day = number(8..<10), day >= 1,
                  let hour = number(11..<13), hour < 24,
                  let minute = number(14..<16), minute < 60,
                  let second = number(17..<19), second < 60,
                  let millisecond = b.count == 24 ? number(20..<23) : 0
            else { return nil }
            let leapYear = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            let daysInMonth = switch month {
            case 2: leapYear ? 29 : 28
            case 4, 6, 9, 11: 30
            default: 31
            }
            guard day <= daysInMonth else { return nil }
            // Days since 1970-01-01, counting years from March so that
            // February's leap day comes last.
            let y = month > 2 ? year : year - 1
            let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
            let days = y * 365 + y / 4 - y / 100 + y / 400 + dayOfYear - 719_468
            // Whole milliseconds until the last step, as the formatter does:
            // that is what makes the result the same `Double`.
            let ms = (((days * 24 + hour) * 60 + minute) * 60 + second) * 1000 + millisecond
            return (Date(timeIntervalSinceReferenceDate: Double(ms) / 1000 - Date.timeIntervalBetween1970AndReferenceDate),
                    b.count == 24)
        }
    }
}
