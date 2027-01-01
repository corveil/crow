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

    /// `date(from:)` reads the shapes Crow writes itself, without the
    /// formatter. A wrong date would be silent and decides when a trial ends,
    /// so these are the edges of every field: each month's first days, last
    /// days and the day after, milliseconds, and each field just out of range.
    @Test func readsWrittenTimesAsAFormatterDoes() {
        func pad(_ value: Int, _ width: Int) -> String { String(format: "%0\(width)d", value) }
        var texts: [String] = []
        for year in [1969, 1970, 2000, 2001, 2026, 2027, 2028, 2100, 9999] {
            for month in 0...13 {
                for day in [0, 1, 28, 29, 30, 31, 32] {
                    texts.append("\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))T23:59:59Z")
                }
            }
        }
        for millisecond in stride(from: 0, through: 999, by: 9) {
            texts.append("2026-12-25T09:30:59.\(pad(millisecond, 3))Z")
            texts.append("2101-03-01T00:00:00.\(pad(millisecond, 3))Z")
        }
        for time in ["00:00:00", "24:00:00", "24:00:01", "23:60:00", "23:59:60", "23:59:61", "12:34:56"] {
            texts += ["2016-12-31T\(time)Z", "2016-12-31T\(time).500Z"]
        }
        // The right length, or nearly, with one thing wrong.
        texts += [
            "2026-12-25t09:30:00Z", "2026-12-25T09:30:00z", "2026-12-25 09:30:00Z", "2026/12/25T09:30:00Z",
            "2026-12-25T09.30.00Z", "2026-12-25T09:3a:00Z", "2026-12-25T09:30:0٥Z", "２０26-12-25T09:30Z",
            "+026-12-25T09:30:00Z", " 026-12-25T09:30:00Z", "2026-12-25T09:30:00,250Z", "2026-12-25T09:30:00.25aZ",
            "2026-12-25T09:30:00.25Z0", "2026-12-25T09:30:00.25Z", "2026-12-25T09:30:00.2500Z",
            "2026-12-25T09:30:00+0000", "2026-12-25T09:30:00Z\n", "0001-01-01T00:00:00Z", "0000-01-01T00:00:00Z",
        ]
        let plain = Self.fresh(fractional: false), fractional = Self.fresh(fractional: true)
        var wrong: [String] = []
        for text in texts {
            let whole = plain.date(from: text), withFraction = fractional.date(from: text)
            if SharedISO8601.plain.date(from: text) != whole { wrong.append("plain \(text)") }
            if SharedISO8601.fractional.date(from: text) != withFraction { wrong.append("fractional \(text)") }
            if ExperimentFlags.parseISO(text) != whole ?? withFraction { wrong.append("parseISO \(text)") }
        }
        #expect(wrong.isEmpty)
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
