import CrowCore
import Foundation

#if canImport(IOKit)
import IOKit
import IOKit.ps
#endif

/// Facts about the machine crowd runs on (crow#1821): the platform UUID the
/// identity is checked against, and what a heartbeat describes. Each reads the
/// system fresh, and none throws: a fact that can't be read is nil or a
/// placeholder.
public enum MachineHost {
    /// The platform's own UUID: `IOPlatformUUID` on macOS, `/etc/machine-id`
    /// (or D-Bus's copy) on Linux. Only its hash is stored, and it is never
    /// sent. Nil when it can't be read.
    public static func platformUUID() -> String? {
        #if canImport(IOKit)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        return value.flatMap(nonBlank)
        #else
        for path in ["/etc/machine-id", "/var/lib/dbus/machine-id"] {
            if let text = try? String(contentsOfFile: path, encoding: .utf8), let id = nonBlank(text) {
                return id
            }
        }
        return nil
        #endif
    }

    /// Whether the machine has a battery. A heartbeat's `always_on` is its
    /// opposite: a machine without one is a desktop or server that stays up.
    public static func hasBattery() -> Bool {
        #if canImport(IOKit)
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return false }
        return sources.contains { source in
            let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
            return description?["Type"] as? String == "InternalBattery"
        }
        #else
        let root = "/sys/class/power_supply"
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        return entries.contains { entry in
            let type = try? String(contentsOfFile: "\(root)/\(entry)/type", encoding: .utf8)
            return type?.trimmingCharacters(in: .whitespacesAndNewlines) == "Battery"
        }
        #endif
    }

    /// `macOS 26.2.0` or `Linux 6.8.0`.
    public static func osDescription() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
        let name = "macOS"
        #elseif os(Linux)
        let name = "Linux"
        #else
        let name = "unknown"
        #endif
        return "\(name) \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// The architecture this build of crowd runs as.
    public static func architecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    /// Logical cores (crow#1832).
    public static func cores() -> Int {
        ProcessInfo.processInfo.activeProcessorCount
    }

    /// The CPU counters since boot, summed over every core (crow#1832):
    /// `host_statistics(HOST_CPU_LOAD_INFO)` on macOS, the `cpu` line of
    /// `/proc/stat` on Linux. Nil when they can't be read.
    public static func cpuTicks() -> CPUTicks? {
        #if canImport(Darwin)
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(machHost, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        let busy = user + system + nice
        return CPUTicks(busy: busy, total: busy + idle)
        #else
        guard let text = try? String(contentsOfFile: "/proc/stat", encoding: .utf8) else { return nil }
        return HostResourceParsing.procStat(text)
        #endif
    }

    /// Total and available memory (crow#1832). macOS: the total from `sysctl
    /// hw.memsize`; available is the empty and file-backed pages, each
    /// counted once (``HostResourceParsing/darwinAvailable(freeCount:speculativeCount:externalPageCount:pageSize:total:)``),
    /// the memory the system can hand out without swapping. Linux:
    /// `MemTotal` and `MemAvailable` from `/proc/meminfo`. Nil when they
    /// can't be read.
    public static func memory() -> MemoryReading? {
        #if canImport(Darwin)
        var total: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname("hw.memsize", &total, &size, nil, 0) == 0, total > 0 else { return nil }
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(machHost, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let available = HostResourceParsing.darwinAvailable(
            freeCount: UInt64(stats.free_count), speculativeCount: UInt64(stats.speculative_count),
            externalPageCount: UInt64(stats.external_page_count),
            pageSize: UInt64(max(0, sysconf(_SC_PAGESIZE))), total: total)
        return MemoryReading(total: Int64(clamping: total), available: Int64(clamping: available))
        #else
        guard let text = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8) else { return nil }
        return HostResourceParsing.meminfo(text)
        #endif
    }

    #if canImport(Darwin)
    /// One send right to the host port, kept: `mach_host_self()` hands out a
    /// new reference on every call.
    private static let machHost = mach_host_self()
    #endif

    /// The short host name: the default label.
    public static func shortHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "unknown-host" }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return MachineIdentity.shortHostName(String(decoding: bytes, as: UTF8.self))
    }

    private static func nonBlank(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

/// `machine.json` in Application Support: this install's machine identity
/// (crow#1821).
///
/// Application Support is per user and per machine, but a Mac migration or a
/// copied folder carries it to another machine. So the id is checked against a
/// hash of the platform UUID on every start, and a copy gets a fresh id (see
/// ``MachineIdentity/resolve(stored:storedUnreadable:hardwareHash:mint:)``).
/// Written with mode 0600, atomically.
///
/// Thread-safe: crowd's RPCs, the heartbeat and log sync share ``shared``.
public final class MachineIdentityStore: @unchecked Sendable {
    public static let fileName = "machine.json"

    /// `~/Library/Application Support/crow/machine.json`, or a per-process
    /// scratch file under a test runner (ADR 0012).
    public static var defaultURL: URL {
        if TestProcess.isRunning {
            return TestProcess.scratchDirectory("appsupport").appendingPathComponent(fileName)
        }
        return AppSupportDirectory.url.appendingPathComponent(fileName)
    }

    /// The one store crowd uses.
    public static let shared = MachineIdentityStore()

    public let url: URL
    private let platformUUID: @Sendable () -> String?
    private let mint: @Sendable () -> UUID
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var cached: MachineIdentityRecord?

    public init(
        url: URL = MachineIdentityStore.defaultURL,
        platformUUID: @escaping @Sendable () -> String? = { MachineHost.platformUUID() },
        mint: @escaping @Sendable () -> UUID = { UUID() },
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.url = url
        self.platformUUID = platformUUID
        self.mint = mint
        self.log = log
    }

    /// The identity: read and checked against this machine's hardware on the
    /// first call (crowd calls it at start), then served from memory. A
    /// missing, unreadable or copied file is replaced with a freshly minted id.
    @discardableResult
    public func current() -> MachineIdentityRecord {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let record = loadLocked()
        cached = record
        return record
    }

    /// Set the label, or clear it (nil or blank) so the machine goes by its
    /// host name. Throws ``MachineIdentity/LabelError`` for a label Corveil
    /// would refuse or cut, or the write's error.
    @discardableResult
    public func setLabel(_ raw: String?) throws -> MachineIdentityRecord {
        let label = try MachineIdentity.normalizedLabel(raw)
        lock.lock(); defer { lock.unlock() }
        var record = cached ?? loadLocked()
        record.label = label
        try write(record)
        cached = record
        return record
    }

    /// Set this machine's dispatch opt-in (crow#1824), or remove it (nil).
    /// `crow machine dispatch disable` keeps the lists and sets `enabled`
    /// false, so a later `enable` with no new lists isn't needed to see them.
    @discardableResult
    public func setDispatch(_ settings: MachineDispatchSettings?) throws -> MachineIdentityRecord {
        lock.lock(); defer { lock.unlock() }
        var record = cached ?? loadLocked()
        record.dispatch = settings
        try write(record)
        cached = record
        return record
    }

    /// Say whether this machine stays up (crow#1832), overriding the battery
    /// rule; nil goes back to it. `crow machine set --always-on`.
    @discardableResult
    public func setAlwaysOn(_ value: Bool?) throws -> MachineIdentityRecord {
        lock.lock(); defer { lock.unlock() }
        var record = cached ?? loadLocked()
        record.alwaysOn = value
        try write(record)
        cached = record
        return record
    }

    /// Set this crowd's weight for the machine `machineID` (crow#1832). Normal
    /// or nil removes it: a machine with none is Normal.
    @discardableResult
    public func setWeight(_ weight: MachineWeight?, for machineID: String) throws -> MachineIdentityRecord {
        let key = machineID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock(); defer { lock.unlock() }
        var record = cached ?? loadLocked()
        var weights = record.weights ?? [:]
        if let weight, weight != .normal { weights[key] = weight } else { weights[key] = nil }
        record.weights = weights.isEmpty ? nil : weights
        try write(record)
        cached = record
        return record
    }

    /// Change the Tailscale switch or crowd's record of its routes (ADR 0056).
    /// Writes only when something changed, and keeps nothing for a switch that
    /// is off with no route left.
    public func updateTailscale(_ change: (inout TailscaleServeSettings) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var record = cached ?? loadLocked()
        var settings = record.tailscale ?? TailscaleServeSettings()
        change(&settings)
        record.tailscale = settings.enabled || !settings.routes.isEmpty ? settings : nil
        guard record != cached else { return }
        try write(record)
        cached = record
    }

    private func loadLocked() -> MachineIdentityRecord {
        let exists = FileManager.default.fileExists(atPath: url.path)
        let stored = exists
            ? (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(MachineIdentityRecord.self, from: $0) }
            : nil
        let resolution = MachineIdentity.resolve(
            stored: stored, storedUnreadable: exists && stored == nil,
            hardwareHash: platformUUID().flatMap(MachineIdentity.hardwareHash(platformUUID:)),
            mint: mint)
        if let reason = resolution.minted {
            switch reason {
            case .missing:
                log("[machine] minted machine id \(resolution.record.machineID)")
            case .unreadable:
                log("[machine] \(url.path) was unreadable; minted machine id \(resolution.record.machineID)")
            case .hardwareMismatch:
                log("[machine] \(url.path) was minted on other hardware (copied from another machine); "
                    + "replaced machine id \(stored?.machineID ?? "?") with \(resolution.record.machineID)")
            }
        }
        if resolution.needsWrite {
            do {
                try write(resolution.record)
            } catch {
                // Still usable for this run; the next start tries again.
                log("[machine] could not write \(url.path): \(error.localizedDescription)")
            }
        }
        return resolution.record
    }

    /// Write `record` atomically, mode 0600: a temp file created 0600 in the
    /// same directory, renamed over the old one.
    private func write(_ record: MachineIdentityRecord) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        let temp = dir.appendingPathComponent(".\(Self.fileName).\(ProcessInfo.processInfo.processIdentifier).tmp")
        try? fm.removeItem(at: temp)
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
        }
        guard rename(temp.path, url.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

extension HostResourceSampler {
    /// A sampler over this machine's own counters (crow#1832).
    public static func live() -> HostResourceSampler {
        HostResourceSampler(cores: { MachineHost.cores() }, ticks: { MachineHost.cpuTicks() },
                            memory: { MachineHost.memory() })
    }
}
