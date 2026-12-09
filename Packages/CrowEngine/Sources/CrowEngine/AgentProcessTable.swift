#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import Foundation

/// The process facts a runtime switch waits on (crow#1624): which processes
/// run under a terminal's pane, whether they are gone yet, and the signal for
/// what is left. A protocol so tests drive a fake process table and clock.
public protocol AgentProcessTable: Sendable {
    /// Every descendant of `pid` (its children, their children, …), not `pid`.
    func descendants(of pid: Int32) -> [Int32]
    /// When the process started, or nil once it is gone. Compared only for
    /// equality, so a pid the kernel reused is never taken for the old process.
    func startTime(_ pid: Int32) -> UInt64?
    func kill(_ pid: Int32, signal: Int32)
}

/// The host's process table.
public struct LiveAgentProcessTable: AgentProcessTable {
    public init() {}

    public func descendants(of pid: Int32) -> [Int32] { ProcessFacts.descendants(of: pid) }

    /// A zombie has exited: it holds no files, so it counts as gone.
    public func startTime(_ pid: Int32) -> UInt64? {
        guard let facts = ProcessFacts.facts(pid), !facts.zombie else { return nil }
        return facts.started
    }

    public func kill(_ pid: Int32, signal: Int32) {
        guard pid > 1 else { return }
        sendSignal(pid, signal)
    }
}

/// `kill(2)`, outside any type whose own `kill` would shadow it.
private func sendSignal(_ pid: Int32, _ signal: Int32) {
    _ = kill(pid, signal)
}

/// Process facts read from the kernel: a process's start time and children.
/// crowd's SDK runner supervisor checks its runners by the same start time.
public enum ProcessFacts {
    /// When the process started, in units that only need to compare equal
    /// for the same process: microseconds since the epoch on macOS, clock
    /// ticks since boot on Linux. Nil when the process is gone.
    public static func startTime(_ pid: Int32) -> UInt64? {
        facts(pid)?.started
    }

    static func facts(_ pid: Int32) -> (started: UInt64, zombie: Bool)? {
        guard pid > 0 else { return nil }
        #if os(Linux)
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")") else { return nil }
        // Fields after `comm`: state is field 3, starttime field 22.
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count > 19, let started = UInt64(fields[19]) else { return nil }
        return (started, fields[0] == "Z")
        #else
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return (UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec), Int32(info.kp_proc.p_stat) == SZOMB)
        #endif
    }

    /// The direct children of `pid`.
    public static func children(of pid: Int32) -> [Int32] {
        guard pid > 0 else { return [] }
        #if os(Linux)
        return linuxParents().filter { $0.value == pid }.map(\.key)
        #else
        var children = [pid_t](repeating: 0, count: 512)
        // Returns a count of pids, not bytes.
        let count = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        return children.prefix(Int(count)).filter { $0 > 0 }
        #endif
    }

    /// Every descendant of `pid`, breadth first. Bounded, so a pid cycle in
    /// a racing read can't loop forever.
    public static func descendants(of pid: Int32) -> [Int32] {
        guard pid > 0 else { return [] }
        #if os(Linux)
        let parents = linuxParents()
        let childrenOf = { (p: Int32) in parents.filter { $0.value == p }.map(\.key) }
        #else
        let childrenOf = children(of:)
        #endif
        var found: [Int32] = []
        var seen: Set<Int32> = [pid]
        var queue = [pid]
        while let next = queue.first, found.count < 4096 {
            queue.removeFirst()
            for child in childrenOf(next) where seen.insert(child).inserted {
                found.append(child)
                queue.append(child)
            }
        }
        return found
    }

    #if os(Linux)
    /// pid → ppid for every process.
    private static func linuxParents() -> [Int32: Int32] {
        var parents: [Int32: Int32] = [:]
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? [] {
            guard let pid = Int32(entry),
                  let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
                  let close = stat.lastIndex(of: ")") else { continue }
            // Fields after `comm`: state, ppid.
            let fields = stat[stat.index(after: close)...].split(separator: " ")
            guard fields.count > 1, let ppid = Int32(fields[1]) else { continue }
            parents[pid] = ppid
        }
        return parents
    }
    #endif
}
