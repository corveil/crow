import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Runs one git command for ``GitManager``.
///
/// Two things `Process.waitUntilExit()` followed by a read can't do:
///
/// - **Read while git runs.** A pipe holds 64 KB. A git that writes more waits
///   for a reader, so reading only after the exit waits for ever.
/// - **Stop a command that went quiet.** git sets itself no limit, and a
///   dropped connection can leave its `ssh` waiting for hours.
enum GitProcess {
    enum End: Equatable {
        case exited(Int32)
        /// Nothing was written for `silenceLimit`, so the command was stopped.
        case stalled
    }

    struct Output {
        let end: End
        let stdout: Data
        let stderr: Data
    }

    /// How often a silent command is looked at.
    private static let tick: TimeInterval = 0.25

    /// Run `args` and block until it ends. Call it from a thread that may
    /// block, not from Swift's shared pool.
    ///
    /// `silenceLimit` is how long the command may write nothing, on stdout or
    /// stderr, before it is stopped; `nil` never stops it. The clock is the
    /// machine's uptime, so time asleep doesn't count.
    static func run(
        _ args: [String],
        environment: [String: String],
        discardingStdout: Bool = false,
        silenceLimit: TimeInterval? = nil,
        killGrace: TimeInterval = 5
    ) throws -> Output {
        let process = Process()
        let out = Pipe(), err = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = discardingStdout ? FileHandle.nullDevice : out
        process.standardError = err
        let exit = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exit.signal() }
        try launch(process)

        var stdout = Stream(out, open: !discardingStdout), stderr = Stream(err, open: true)
        var heard = DispatchTime.now()
        var exited = false
        while stdout.open || stderr.open {
            if read(&stdout, &stderr, timeout: exited ? 0 : tick) {
                heard = .now()
                continue
            }
            // git is gone and its output is read. Something it left running
            // still holds the pipe, and may for hours: don't wait for that.
            if exited { break }
            exited = exit.wait(timeout: .now()) == .success
            if !exited, let silenceLimit, DispatchTime.now() > heard + silenceLimit {
                stop(process, grace: killGrace, exit: exit)
                return Output(end: .stalled, stdout: stdout.data, stderr: stderr.data)
            }
        }
        if !exited { exit.wait() }
        release(process)
        return Output(end: .exited(process.terminationStatus), stdout: stdout.data, stderr: stderr.data)
    }

    /// Start `process` so that SIGTERM reaches it. A dispatch thread blocks
    /// SIGTERM and on Linux a child starts with its thread's blocked signals,
    /// so git would never see the signal it cleans up its lock files on.
    private static func launch(_ process: Process) throws {
        var term = sigset_t(), before = sigset_t()
        sigemptyset(&term)
        sigaddset(&term, SIGTERM)
        pthread_sigmask(SIG_UNBLOCK, &term, &before)
        defer { pthread_sigmask(SIG_SETMASK, &before, nil) }
        try process.run()
    }

    /// End git and what it started (`ssh`, `git-remote-https`, a hook): SIGTERM,
    /// then SIGKILL to what is left after `grace`. `Process` makes its child the
    /// leader of its own group, on macOS and on Linux. The group is signalled
    /// only while it has members, when its id can't have been reused.
    private static func stop(_ process: Process, grace: TimeInterval, exit: DispatchSemaphore) {
        let pid = process.processIdentifier
        let target = getpgid(pid) == pid ? -pid : pid
        kill(target, SIGTERM)
        let deadline = DispatchTime.now() + grace
        while kill(target, 0) == 0, DispatchTime.now() < deadline { usleep(50_000) }
        if kill(target, 0) == 0 { kill(target, SIGKILL) }
        if exit.wait(timeout: .now() + 2) == .success { release(process) }
    }

    /// Let Foundation let go of a `process` that has ended. On Linux it does so
    /// only in `waitUntilExit()`. Without it the process and our ends of its
    /// pipes stay for good: two open files for every git command.
    private static func release(_ process: Process) { process.waitUntilExit() }

    /// One of git's outputs, and what was read from it.
    private struct Stream {
        /// Kept, because it closes the descriptor when it goes.
        private let pipe: Pipe
        let fd: Int32
        var open: Bool
        var data = Data()

        init(_ pipe: Pipe, open: Bool) {
            self.pipe = pipe
            self.fd = pipe.fileHandleForReading.fileDescriptor
            self.open = open
        }

        mutating func readOnce() {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = buffer.withUnsafeMutableBytes { bytes in
                #if canImport(Darwin)
                Darwin.read(fd, bytes.baseAddress, bytes.count)
                #elseif canImport(Glibc)
                Glibc.read(fd, bytes.baseAddress, bytes.count)
                #else
                Musl.read(fd, bytes.baseAddress, bytes.count)
                #endif
            }
            if count > 0 {
                data.append(contentsOf: buffer[..<count])
            } else if count == 0 || errno != EINTR {
                open = false
            }
        }
    }

    /// Wait up to `timeout` for output and read it. False when there was none.
    private static func read(_ a: inout Stream, _ b: inout Stream, timeout: TimeInterval) -> Bool {
        // `poll` skips a negative descriptor.
        var fds = [a, b].map { pollfd(fd: $0.open ? $0.fd : -1, events: Int16(POLLIN), revents: 0) }
        guard poll(&fds, nfds_t(fds.count), Int32(timeout * 1000)) > 0 else { return false }
        if fds[0].revents != 0 { a.readOnce() }
        if fds[1].revents != 0 { b.readOnce() }
        return true
    }

    /// `stderr` without the progress meter, as a terminal would leave it: each
    /// update ends in a carriage return and is overwritten by the next, and a
    /// finished meter's last line (`Receiving objects: 100% (9/9), done.`) says
    /// nothing about a failure. Nor do the two lines `--progress` adds to a push,
    /// `Delta compression using up to 12 threads` and `Total 3 (delta 0), …`.
    static func withoutProgress(_ stderr: String) -> String {
        // By Unicode scalar: Swift reads "\r\n" as one character.
        stderr.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line -> String? in
            let shown = line.split(separator: "\r").last { part in
                !part.allSatisfy { $0 == " " }
            }
            guard let shown else { return line.isEmpty ? "" : nil }
            let text = String(String.UnicodeScalarView(shown))
            let isMeter = text.range(
                of: #"^(remote: )?([^:]+: +\d+(% \(\d+/\d+\)|, done\.)|Total \d+ \(delta \d+\)|Delta compression using )"#,
                options: .regularExpression) != nil
            return isMeter ? nil : text
        }.joined(separator: "\n")
    }
}
