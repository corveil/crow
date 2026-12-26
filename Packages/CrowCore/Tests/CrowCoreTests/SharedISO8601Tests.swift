import Foundation
import Testing
@testable import CrowCore

/// The shared formatters must write and read exactly what a formatter built
/// for one call does, from any number of threads.
@Suite struct SharedISO8601Tests {
    private static func fresh(fractional: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        if fractional { formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }
        return formatter
    }

    private static let dates: [Date] = {
        // Rounding edges, the epoch, before it, and the far ends.
        var dates = [0, -0.5, 0.0004, 0.0005, 0.9994, 0.9996, 1_766_655_000, 1_766_655_000.25, 1_766_655_000.9999,
                     -62_135_596_800, -14_182_940.123, 253_402_300_799.999, 951_827_696.5]
            .map(Date.init(timeIntervalSince1970:))
        dates += [.distantPast, .distantFuture, Date()]
        dates += (0..<400).map { Date(timeIntervalSince1970: 1_700_000_000 + Double($0) * 86_399.137) }
        return dates
    }()

    private static let texts = [
        "2026-12-25T09:30:00Z", "2026-12-25T09:30:00.250Z", "2026-12-25T09:30:00.123456Z", "2026-12-25T09:30:00.1Z",
        "2026-12-25T09:30:00+02:00", "2026-12-25T09:30:00.250-0800", "2026-12-25 09:30:00Z", "2026-12-25",
        "2026-02-30T09:30:00Z", "2026-12-25T25:61:00Z", "2026-12-25T09:30:00", "2026-12-25T09:30:00Z trailing",
        " 2026-12-25T09:30:00Z", "20261225T093000Z", "not a date", "", "é",
    ]

    @Test func writesWhatAFreshFormatterWrites() {
        for date in Self.dates {
            #expect(SharedISO8601.plain.string(from: date) == Self.fresh(fractional: false).string(from: date))
            #expect(SharedISO8601.fractional.string(from: date) == Self.fresh(fractional: true).string(from: date))
        }
    }

    /// Reading a bad string must not change how the next one reads.
    @Test func readsWhatAFreshFormatterReads() {
        for text in Self.texts + Self.texts.reversed() {
            let plain = Self.fresh(fractional: false).date(from: text)
            let fractional = Self.fresh(fractional: true).date(from: text)
            #expect(SharedISO8601.plain.date(from: text) == plain, "\(text)")
            #expect(SharedISO8601.fractional.date(from: text) == fractional, "\(text)")
            #expect(RuntimeSessionStatus.parseTimestamp(text) == fractional ?? plain, "\(text)")
        }
    }

    @Test func threadsShareThemSafely() {
        let dates = Self.dates
        let plain = dates.map { Self.fresh(fractional: false).string(from: $0) }
        let fractional = dates.map { Self.fresh(fractional: true).string(from: $0) }
        let wrong = Counter()
        DispatchQueue.concurrentPerform(iterations: 20_000) { step in
            let index = step % dates.count
            if SharedISO8601.plain.string(from: dates[index]) != plain[index] { wrong.add() }
            if SharedISO8601.fractional.string(from: dates[index]) != fractional[index] { wrong.add() }
            if step % 3 == 0, SharedISO8601.fractional.date(from: "2026-12-25T09:30:00.250Z")
                != Date(timeIntervalSince1970: 1_798_191_000.25) { wrong.add() }
        }
        #expect(wrong.value == 0)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
}
