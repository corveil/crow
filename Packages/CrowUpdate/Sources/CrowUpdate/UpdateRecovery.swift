#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import CrowCore
import Foundation

/// Finishing an update that lost its supervisor: a power cut, or a kill.
public enum UpdateRecovery {
    public enum Result: Equatable {
        case nothing
        /// A supervisor is at work on it: this `crowd` must not start.
        case inProgress
        case finished(UpdateRecord)
    }

    /// Called by `crowd` while it holds the store lock and before it opens any
    /// state, unless it is on trial itself.
    ///
    /// - Parameter supervised: whether a supervisor started this `crowd`. It
    ///   then looks after the record.
    public static func run(
        folder: UpdateFolder, supervised: Bool,
        log: (String) -> Void = { CrowLog.info("[crowd] update: \($0)") }
    ) throws -> Result {
        guard var record = folder.record(), !record.phase.isFinal else { return .nothing }
        // A build the old `crowd` had started is lost with it, supervisor or not.
        if supervised, record.phase != .building { return .nothing }
        let lock = SupervisorLock.acquire(in: folder)
        guard lock != nil || record.phase == .building else { return .inProgress }
        defer { withExtendedLifetime(lock) {} }
        switch record.phase {
        case .building, .stopping, .snapshotting:
            try folder.advance(&record, to: .failed, reason: "Crow stopped before the new build was tried.")
        case .watching:
            try folder.advance(&record, to: .done)
        case .preparing, .trial, .restoring:
            // The pointer is written before the record, so it decides.
            if record.phase == .trial, let to = record.to, folder.active()?.build == to {
                try folder.advance(&record, to: .done)
            } else {
                log("the trial of \(record.to?.sha ?? "?") was cut short; putting the state back")
                try StateSnapshot(folder: folder.snapshot(record.id), state: record.state).restore()
                try folder.advance(
                    &record, to: .rolledBack, reason: record.reason ?? "Crow stopped during the trial.")
            }
        case .done, .failed, .rolledBack: return .nothing
        }
        return .finished(record)
    }
}

/// Starting the build an update put in place of the one that was launched.
///
/// The desktop app, the login item and the shell each start their own path to
/// `crowd`. An update changes none of them. The first thing that binary does is
/// look here, and become the active build instead.
public enum ActiveBuildLauncher {
    /// The program to run in place of `executable`, or nil to go on. Nil too
    /// when the base build was rebuilt by hand since: that one is newer.
    public static func replacement(for executable: String, folder: UpdateFolder = .live) -> String? {
        guard let active = folder.active() else { return nil }
        let directory = (executable as NSString).deletingLastPathComponent
        guard directory == (active.base.path as NSString).deletingLastPathComponent,
              BaseBinary.read(active.base.path) == active.base else { return nil }
        let target = active.build.directory + "/" + (executable as NSString).lastPathComponent
        return FileManager.default.isExecutableFile(atPath: target) ? target : nil
    }

    /// Becomes the active build. Returns only when there is none, or when it
    /// can't be started.
    public static func run(_ arguments: [String] = CommandLine.arguments, folder: UpdateFolder = .live) {
        guard let executable = ownPath(), let target = replacement(for: executable, folder: folder) else { return }
        replaceProcess(with: target, arguments: Array(arguments.dropFirst()))
    }

    /// Whether a rollback that a person asked for has still to run: crowd was
    /// down when they asked, or went down before it began. The launched binary
    /// then runs it, before the build they want to leave can start.
    public static func rollbackWaits(for executable: String?, folder: UpdateFolder = .live) -> Bool {
        guard let record = folder.record(), record.kind == .rollback, record.phase == .stopping,
              let executable, executable == record.base.path, BaseBinary.read(executable) == record.base else { return false }
        return SupervisorLock.acquire(in: folder) != nil
    }

    /// The path to register for starting `executable` later. A build that an
    /// update put in place is removed one day; the binary it replaced stays.
    public static func launchPath(for executable: String, folder: UpdateFolder = .live) -> String {
        guard let active = folder.active(),
              (executable as NSString).deletingLastPathComponent == active.build.directory else { return executable }
        return ((active.base.path as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent((executable as NSString).lastPathComponent)
    }

    /// `execv`, which returns only on failure. Open files that aren't marked to
    /// close stay open in the new program, so they are marked first: a socket
    /// left open would keep crowd's port.
    public static func replaceProcess(with program: String, arguments: [String]) {
        for descriptor in 3..<Int32(min(getdtablesize(), 65_536)) {
            let flags = fcntl(descriptor, F_GETFD)
            if flags >= 0, flags & FD_CLOEXEC == 0 { _ = fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) }
        }
        var argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) } + [nil]
        execv(program, &argv)
        for pointer in argv { free(pointer) }
    }

    /// This process's program, with symlinks resolved.
    public static func ownPath() -> String? {
        #if canImport(Darwin)
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0, let real = realpath(buffer, nil) else { return nil }
        #else
        guard let real = realpath("/proc/self/exe", nil) else { return nil }
        #endif
        defer { free(real) }
        return String(cString: real)
    }
}
