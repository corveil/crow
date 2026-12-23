import Foundation

// The host-resource sampler (crow#1832): cores, a one-minute CPU average, and
// total and available memory. The platform reads (`host_statistics` and
// `sysctl` on macOS, `/proc` on Linux) live in CrowPersistence's
// `MachineHost`; the parsing and the averaging are here, so they're
// unit-tested on both platforms.

/// Cumulative CPU time since boot, across every core, in the platform's
/// ticks. Only differences between two readings mean anything.
public struct CPUTicks: Sendable, Equatable {
    /// Ticks spent doing anything but idling.
    public var busy: UInt64
    /// Every tick, idle included.
    public var total: UInt64

    public init(busy: UInt64, total: UInt64) {
        self.busy = busy
        self.total = total
    }
}

/// Total and available memory, in bytes.
public struct MemoryReading: Sendable, Equatable {
    public var total: Int64
    public var available: Int64

    public init(total: Int64, available: Int64) {
        self.total = total
        self.available = available
    }
}

/// Parsing Linux's `/proc` files, macOS's page counts, and the CPU share
/// between two readings.
public enum HostResourceParsing {
    /// The aggregate `cpu` line of `/proc/stat`: `user nice system idle iowait
    /// irq softirq steal guest guest_nice`. Idle is `idle + iowait`; `guest`
    /// and `guest_nice` are already counted in `user` and `nice`, so they are
    /// left out of the total. Nil when the line is missing or short.
    public static func procStat(_ text: String) -> CPUTicks? {
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("cpu ") }) else { return nil }
        let fields = line.split(separator: " ").dropFirst().compactMap { UInt64($0) }
        guard fields.count >= 4 else { return nil }
        let counted = Array(fields.prefix(8))
        let idle = counted[3] + (counted.count > 4 ? counted[4] : 0)
        let total = counted.reduce(0, +)
        return CPUTicks(busy: total - idle, total: total)
    }

    /// `MemTotal` and `MemAvailable` from `/proc/meminfo`, in bytes. A kernel
    /// older than 3.14 has no `MemAvailable`: then `MemFree + Buffers +
    /// Cached`. Nil without `MemTotal`.
    public static func meminfo(_ text: String) -> MemoryReading? {
        var kB: [String: Int64] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = parts[1].split(separator: " ").first.flatMap { Int64($0) }
            if let value { kB[String(parts[0])] = value }
        }
        guard let total = kB["MemTotal"], total > 0 else { return nil }
        let available = kB["MemAvailable"]
            ?? ((kB["MemFree"] ?? 0) + (kB["Buffers"] ?? 0) + (kB["Cached"] ?? 0))
        return MemoryReading(total: total * 1024, available: min(total, max(0, available)) * 1024)
    }

    /// macOS's available memory, in bytes, from `host_statistics64(HOST_VM_INFO64)`'s
    /// page counts: pages that hold nothing, plus file-backed pages, which the
    /// system can drop without swapping. Each page counts once. `free_count`
    /// already includes the speculative pages (`mach/vm_statistics.h` says
    /// so), and they are file-backed too, inside `external_page_count`
    /// (active + inactive + speculative is external + internal). So the
    /// speculative pages come out of the free ones, and are counted with the
    /// file-backed. At most `total`.
    public static func darwinAvailable(
        freeCount: UInt64, speculativeCount: UInt64, externalPageCount: UInt64, pageSize: UInt64, total: UInt64
    ) -> UInt64 {
        let empty = freeCount - min(freeCount, speculativeCount)
        let (bytes, overflow) = (empty + externalPageCount).multipliedReportingOverflow(by: pageSize)
        return overflow ? total : min(total, bytes)
    }

    /// The busy share of the time between two readings, 0 to 1. Nil when no
    /// time passed or the counters went backwards (a wrap, or a reset).
    public static func utilization(from older: CPUTicks, to newer: CPUTicks) -> Double? {
        guard newer.total > older.total, newer.busy >= older.busy else { return nil }
        let busy = Double(newer.busy - older.busy)
        let total = Double(newer.total - older.total)
        return min(1, max(0, busy / total))
    }
}

/// Takes host samples, keeping the CPU readings of the last two minutes so
/// each sample's CPU is the average over about one (crow#1832).
///
/// crowd calls ``sample()`` on every heartbeat (every 30 s) while
/// `machines.picker` is on, and when the picker scores this machine, so the
/// readings are about 30 s apart and a sample averages over the newest one at
/// least ``window`` old. Until one is that old, it averages over the oldest it
/// has; with none at least a second old, it reads twice, ``shortWait`` apart.
/// ``prime()`` takes a first reading at start, and the newest reading older
/// than ``keep`` is kept, so with no heartbeat (`machines.identity` off) a
/// sample averages over the time since the last one rather than pausing for
/// a fresh pair: the pause is left for a sample within a second of start.
///
/// Thread-safe: the heartbeat and the RPCs share one.
public final class HostResourceSampler: @unchecked Sendable {
    /// The CPU average's span.
    public static let window: TimeInterval = 60
    /// Readings older than this are dropped, all but the newest of them.
    static let keep: TimeInterval = 2 * window
    /// The shortest span a CPU average is taken over.
    static let minimumSpan: TimeInterval = 1
    /// The gap between two back-to-back readings when there is nothing older.
    public static let shortWait: TimeInterval = 0.25

    private struct Reading {
        let ticks: CPUTicks
        let at: Date
    }

    private let cores: @Sendable () -> Int
    private let ticks: @Sendable () -> CPUTicks?
    private let memory: @Sendable () -> MemoryReading?
    private let now: @Sendable () -> Date
    private let pause: @Sendable (TimeInterval) -> Void
    private let lock = NSLock()
    private var readings: [Reading] = []

    public init(
        cores: @escaping @Sendable () -> Int,
        ticks: @escaping @Sendable () -> CPUTicks?,
        memory: @escaping @Sendable () -> MemoryReading?,
        now: @escaping @Sendable () -> Date = { Date() },
        pause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.cores = cores
        self.ticks = ticks
        self.memory = memory
        self.now = now
        self.pause = pause
    }

    /// Take a CPU reading without sampling, so the first sample has
    /// something to average from.
    public func prime() {
        lock.withLock { _ = record() }
    }

    /// This machine's resources now.
    public func sample() -> HostResources {
        lock.withLock {
            var newest = record()
            var cpu: Double?
            if let first = newest {
                if let base = base(before: first.at) {
                    cpu = HostResourceParsing.utilization(from: base.ticks, to: first.ticks)
                } else {
                    pause(Self.shortWait)
                    if let again = record() {
                        cpu = HostResourceParsing.utilization(from: first.ticks, to: again.ticks)
                        newest = again
                    }
                }
            }
            let mem = memory()
            let count = cores()
            return HostResources(
                cores: count > 0 ? count : nil, cpuUtilization: cpu,
                memoryTotalBytes: mem?.total, memoryAvailableBytes: mem?.available,
                sampledAt: newest?.at ?? now())
        }
    }

    /// Read the CPU counters, keep the reading, and drop the ones too old to
    /// matter (all but the newest of them: a base to average from). Nil when
    /// the counters can't be read.
    private func record() -> Reading? {
        let at = now()
        readings.removeAll { $0.at > at }
        if let newestOld = readings.lastIndex(where: { at.timeIntervalSince($0.at) > Self.keep }), newestOld > 0 {
            readings.removeFirst(newestOld)
        }
        guard let t = ticks() else { return nil }
        let reading = Reading(ticks: t, at: at)
        readings.append(reading)
        return reading
    }

    /// The reading to average from: the newest at least ``window`` before
    /// `at`, else the oldest at least ``minimumSpan`` before it.
    private func base(before at: Date) -> Reading? {
        let older = readings.filter { at.timeIntervalSince($0.at) >= Self.minimumSpan }
        return older.last { at.timeIntervalSince($0.at) >= Self.window } ?? older.first
    }
}
