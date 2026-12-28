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

    private init(_ options: ISO8601DateFormatter.Options) {
        formatter.formatOptions = options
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
    public func date(from string: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return formatter.date(from: string)
    }
}
