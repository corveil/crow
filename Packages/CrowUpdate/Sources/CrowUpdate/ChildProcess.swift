#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// How a `crowd` the supervisor started ended.
public enum ChildEnd: Sendable, Equatable {
    case exited(Int32)
    case signalled(Int32)

    init(status: Int32) {
        let signal = status & 0x7f
        self = signal == 0 ? .exited((status >> 8) & 0xff) : .signalled(signal)
    }

    var text: String {
        switch self {
        case .exited(let code): "exited with code \(code)"
        case .signalled(let signal): "was ended by signal \(signal)"
        }
    }
}

/// The supervisor's child. Spawned with `posix_spawn`, not `Process`: the
/// child has to stay in this process group, so a login item or Ctrl-C reaches
/// it as it reached the `crowd` it replaces.
struct ChildProcess {
    let pid: pid_t

    static func spawn(_ executable: String, _ arguments: [String], environment: [String: String]) throws -> ChildProcess {
        #if canImport(Darwin)
        var attributes: posix_spawnattr_t?
        #else
        var attributes = posix_spawnattr_t()
        #endif
        guard posix_spawnattr_init(&attributes) == 0 else { throw UpdateError("posix_spawnattr_init failed") }
        defer { posix_spawnattr_destroy(&attributes) }
        // A blocked or ignored SIGTERM would be inherited, and then the child
        // can't be stopped.
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGPIPE, SIGCHLD] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        #if canImport(Darwin)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        #else
        posix_spawnattr_setflags(&attributes, 0x04 | 0x08)  // SETSIGDEF | SETSIGMASK
        #endif

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in argv + envp { free(pointer) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, nil, &attributes, &argv, &envp)
        guard result == 0 else { throw UpdateError("Couldn't start \(executable): \(String(cString: strerror(result)))") }
        return ChildProcess(pid: pid)
    }

    /// How it ended, or nil while it runs.
    func poll() -> ChildEnd? { wait(WNOHANG) }

    /// Blocks until it ends.
    func waitUntilEnd() -> ChildEnd {
        while true { if let end = wait(0) { return end } }
    }

    private func wait(_ options: Int32) -> ChildEnd? {
        var status: Int32 = 0
        let result = waitpid(pid, &status, options)
        if result == pid { return ChildEnd(status: status) }
        // Somebody else collected it.
        if result < 0, errno == ECHILD { return .exited(0) }
        return nil
    }

    /// Asks it to stop, then makes it.
    func stop(grace: TimeInterval) {
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline {
            if poll() != nil { return }
            usleep(50_000)
        }
        kill(pid, SIGKILL)
        _ = waitUntilEnd()
    }
}

/// SIGTERM and SIGINT for the supervisor: passed on to the `crowd` it runs.
public enum SupervisorSignals {
    nonisolated(unsafe) static var child: pid_t = 0
    nonisolated(unsafe) public internal(set) static var stopRequested: sig_atomic_t = 0

    /// Called once by `crowd --supervise-update`, never by a test.
    public static func install() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number) { _ in
                SupervisorSignals.stopRequested = 1
                if SupervisorSignals.child > 0 { kill(SupervisorSignals.child, SIGTERM) }
            }
        }
        // The thread that became this process may have had them blocked.
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        for number in [SIGTERM, SIGINT, SIGHUP] { sigaddset(&unblocked, number) }
        sigprocmask(SIG_UNBLOCK, &unblocked, nil)
    }
}

/// Held by a supervisor for as long as it lives, and by nothing it starts. The
/// system drops it when the process dies, so unlike a stored pid it can't name
/// another process after a reboot.
final class SupervisorLock {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }

    static func acquire(in folder: UpdateFolder) -> SupervisorLock? {
        try? FileManager.default.createDirectory(
            at: folder.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(folder.root.appendingPathComponent("supervisor.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return SupervisorLock(descriptor: descriptor)
    }
}
