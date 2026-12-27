import CrowCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// A child process in its own process group, started with exactly the
/// environment it is given and never crowd's own (crow#1616).
///
/// Every `claude auth` command and the account probe run through this:
///
/// - `posix_spawn` with `POSIX_SPAWN_SETPGROUP`, so cancel, timeout and
///   shutdown can stop the whole group (`claude` may start helpers), with a
///   SIGKILL to the group ``ClaudeAuth/killGrace`` after the SIGTERM.
/// - stdin, stdout and stderr are pipes. Stdout is read off-thread; stderr is
///   drained and dropped, so a chatty child can never block on a full pipe and
///   nothing it says reaches crowd's log.
///   `mergeStderr` sends stderr into the stdout pipe instead, for a caller
///   that reads it (the AWS CLI's, crow#2014).
/// - SIGPIPE is reset to its default in the child (crowd ignores it).
///
/// Nothing here logs: arguments, environment and output may hold a sign-in
/// link or code.
final class ClaudeChildProcess: @unchecked Sendable {
    let pid: pid_t
    private let stdinFD: Int32
    private let lock = NSLock()
    private var stdinOpen = true
    private var exitStatus: Int32?
    private var exitWaiters: [CheckedContinuation<Int32, Never>] = []

    /// Stdout as it arrives, in chunks. Finishes at EOF.
    let stdout: AsyncStream<Data>

    struct SpawnError: Error, CustomStringConvertible {
        let description: String
    }

    private init(pid: pid_t, stdinFD: Int32, stdout: AsyncStream<Data>) {
        self.pid = pid
        self.stdinFD = stdinFD
        self.stdout = stdout
    }

    static func start(
        executable: String, arguments: [String], environment: [String: String], cwd: String,
        mergeStderr: Bool = false
    ) throws -> ClaudeChildProcess {
        var inPipe: [Int32] = [-1, -1], outPipe: [Int32] = [-1, -1], errPipe: [Int32] = [-1, -1]
        guard pipe(&inPipe) == 0 else { throw SpawnError(description: "pipe failed") }
        guard pipe(&outPipe) == 0 else {
            close(inPipe[0]); close(inPipe[1])
            throw SpawnError(description: "pipe failed")
        }
        guard pipe(&errPipe) == 0 else {
            for fd in inPipe + outPipe { close(fd) }
            throw SpawnError(description: "pipe failed")
        }
        // No end of any pipe leaks into another child crowd starts; dup2 below
        // clears the flag on the child's own 0/1/2.
        for fd in inPipe + outPipe + errPipe { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        #if os(macOS)
        var actions: posix_spawn_file_actions_t?
        var attrs: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attrs = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, mergeStderr ? outPipe[1] : errPipe[1], STDERR_FILENO)
        _ = cwd.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) }

        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        var flags = Int32(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF)
        #if os(macOS)
        flags |= Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
        #endif
        posix_spawnattr_setflags(&attrs, Int16(flags))
        posix_spawnattr_setpgroup(&attrs, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGPIPE)
        posix_spawnattr_setsigdefault(&attrs, &defaults)

        let argv = [executable] + arguments
        let envp = environment.map { "\($0.key)=\($0.value)" }
        var pid: pid_t = 0
        let rc = withCStrings(argv) { argvPtr in
            withCStrings(envp) { envPtr in
                posix_spawn(&pid, executable, &actions, &attrs, argvPtr, envPtr)
            }
        }
        close(inPipe[0]); close(outPipe[1]); close(errPipe[1])
        guard rc == 0 else {
            close(inPipe[1]); close(outPipe[0]); close(errPipe[0])
            throw SpawnError(description: "could not start \((executable as NSString).lastPathComponent) (\(rc))")
        }

        let (stream, continuation) = AsyncStream<Data>.makeStream()
        let child = ClaudeChildProcess(pid: pid, stdinFD: inPipe[1], stdout: stream)
        let outFD = outPipe[0], errFD = errPipe[0]
        DispatchQueue.global().async {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = read(outFD, &buffer, buffer.count)
                if n > 0 {
                    continuation.yield(Data(buffer[0..<n]))
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(outFD)
            continuation.finish()
        }
        DispatchQueue.global().async {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = read(errFD, &buffer, buffer.count)
                if n > 0 || (n < 0 && errno == EINTR) { continue }
                break
            }
            close(errFD)
        }
        let childPID = pid
        DispatchQueue.global().async {
            var status: Int32 = 0
            while waitpid(childPID, &status, 0) < 0 && errno == EINTR {}
            child.finish(Self.decode(status))
        }
        return child
    }

    /// Exit code, or 128 + the signal that ended it.
    static func decode(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    private func finish(_ code: Int32) {
        lock.lock()
        exitStatus = code
        let waiters = exitWaiters
        exitWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume(returning: code) }
    }

    var hasExited: Bool {
        lock.lock()
        defer { lock.unlock() }
        return exitStatus != nil
    }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let status = exitStatus {
                lock.unlock()
                continuation.resume(returning: status)
            } else {
                exitWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    /// Write to stdin. Throws when stdin is closed or the child is gone.
    func writeStdin(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        guard stdinOpen else { throw SpawnError(description: "stdin closed") }
        var offset = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < raw.count {
                let n = write(stdinFD, base + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SpawnError(description: "write failed")
                }
                offset += n
            }
        }
    }

    func closeStdin() {
        lock.lock()
        defer { lock.unlock() }
        guard stdinOpen else { return }
        stdinOpen = false
        close(stdinFD)
    }

    /// SIGTERM to the whole process group, then SIGKILL to whatever is left of
    /// it after `grace`. Returns at once; the kill happens in the background.
    ///
    /// A process group's id is not reused while any process is still in the
    /// group, so the group is signalled only while it has members: nothing is
    /// sent when it is already empty (the leader reaped and no helper left).
    /// During the grace it is checked every ``groupPoll``, and the SIGKILL is
    /// skipped once it empties. So a group that has fully exited could only
    /// have its id reused inside one poll interval, not across the whole grace.
    func terminateGroup(grace: Duration = ClaudeAuth.killGrace) {
        guard signalGroup() else { return }
        let group = pid
        Task.detached { await Self.killAfterGrace(group: group, grace: grace) }
    }

    /// ``terminateGroup(grace:)``, returning only once the group is gone (with
    /// the SIGKILL sent if it outlived `grace`). For crowd's shutdown, where a
    /// follow-up left running in the background would die with crowd and let
    /// a helper that ignores SIGTERM outlive it.
    func stopGroup(grace: Duration = ClaudeAuth.killGrace) async {
        guard signalGroup() else { return }
        await Self.killAfterGrace(group: pid, grace: grace)
    }

    /// Close stdin and SIGTERM the group. False when it has no members left.
    private func signalGroup() -> Bool {
        closeStdin()
        guard kill(-pid, 0) == 0 else { return false }
        _ = kill(-pid, SIGTERM)
        return true
    }

    /// Wait up to `grace` for the group to empty, then SIGKILL what is left.
    /// Cancelled, it kills at once.
    private static func killAfterGrace(group: pid_t, grace: Duration) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: grace)
        while clock.now < deadline {
            do { try await Task.sleep(for: groupPoll) } catch { break }
            if kill(-group, 0) != 0 { return }
        }
        _ = kill(-group, SIGKILL)
    }

    /// How often ``terminateGroup(grace:)`` checks whether the group has emptied.
    static let groupPoll: Duration = .milliseconds(100)
}

/// Run `body` with a NULL-terminated C string array.
private func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
    let pointers = strings.map { strdup($0) } + [nil]
    defer { for p in pointers { free(p) } }
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
}

/// One finished `claude auth` command or probe.
struct ClaudeCommandResult: Sendable, Equatable {
    /// Nil when it couldn't start or was stopped at its timeout.
    var exitCode: Int32?
    /// At most ``ClaudeAuth/outputCap`` bytes, decoded as UTF-8.
    var stdout: String
    var timedOut = false
}

enum ClaudeCommand {
    /// Run a command to completion: stdout kept up to `cap` bytes (the rest is
    /// read and dropped), stderr drained (or in `stdout` with `mergeStderr`), the whole process group stopped at
    /// `timeout`.
    static func run(
        executable: String, arguments: [String], environment: [String: String], cwd: String,
        timeout: Duration = ClaudeAuth.commandTimeout, cap: Int = ClaudeAuth.outputCap, mergeStderr: Bool = false
    ) async -> ClaudeCommandResult {
        let child: ClaudeChildProcess
        do {
            child = try ClaudeChildProcess.start(
                executable: executable, arguments: arguments, environment: environment, cwd: cwd,
                mergeStderr: mergeStderr)
        } catch {
            return ClaudeCommandResult(exitCode: nil, stdout: "")
        }
        child.closeStdin()
        let collect = Task { () -> Data in
            var kept = Data()
            for await chunk in child.stdout where kept.count < cap {
                kept.append(chunk.prefix(cap - kept.count))
            }
            return kept
        }
        let fired = ClaudeTimeoutFlag()
        let timer = Task {
            try await Task.sleep(for: timeout)
            fired.set()
            child.terminateGroup()
        }
        let code = await child.waitForExit()
        timer.cancel()
        // A helper left in the group can hold stdout open after the command
        // itself exited; it gets a moment, then the group is stopped.
        let lingering = Task {
            try await Task.sleep(for: .seconds(2))
            child.terminateGroup()
        }
        let out = await collect.value
        lingering.cancel()
        let timedOut = fired.isSet
        return ClaudeCommandResult(
            exitCode: timedOut ? nil : code, stdout: String(decoding: out, as: UTF8.self), timedOut: timedOut)
    }
}

/// Set once, by a timeout that fired.
final class ClaudeTimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
