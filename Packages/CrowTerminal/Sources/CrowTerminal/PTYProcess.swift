#if canImport(Glibc)
import Glibc
import CPty  // exposes openpty(3) from <pty.h>; libc's Glibc module doesn't
#else
import Darwin
#endif
import Foundation

enum PTYProcessError: Error {
    case openptyFailed
    case spawnFailed(Int32)
}

/// Minimal pseudo-terminal wrapper for running a shell command and streaming I/O.
public final class PTYProcess: @unchecked Sendable {
    #if canImport(Glibc)
    /// `POSIX_SPAWN_SETSID` from glibc `<spawn.h>` (0x80). Swift 6.1's Glibc
    /// module does not import this macro — using `POSIX_SPAWN_SETSID` by name
    /// fails to compile on the Linux CI image (verified CROW-645).
    static let linuxPosixSpawnSetsid: Int16 = 0x80
    /// `POSIX_SPAWN_SETSIGMASK`, not imported either.
    static let linuxPosixSpawnSetsigmask: Int16 = 0x08
    #endif

    /// The open master and the child on its other end, from one `start()`.
    /// The read source's cancel handler holds it, so teardown finishes even when
    /// the last reference to the `PTYProcess` is already gone. After `start()`
    /// it is only touched on `readQueue`.
    private final class Attachment: @unchecked Sendable {
        var masterFD: Int32
        var childPID: pid_t

        init(masterFD: Int32, childPID: pid_t) {
            self.masterFD = masterFD
            self.childPID = childPID
        }

        /// Close the master, then signal and reap a child that is still running.
        /// The order matters. On macOS, closing a tty waits for its unread output
        /// to drain. The tmux server closes this client's tty as soon as the
        /// client is signalled, so if the master is still open and nobody reads
        /// it, that `close` blocks the server, and every terminal on it freezes
        /// until the SIGKILL `killGraceMilliseconds` later.
        func tearDown() {
            if masterFD >= 0 {
                close(masterFD)
                masterFD = -1
            }
            if childPID > 0 {
                let pid = childPID
                childPID = -1
                kill(pid, SIGTERM)
                PTYProcess.forceReap(pid)
            }
        }
    }

    /// How long a child gets between SIGTERM and SIGKILL.
    static let killGraceMilliseconds = 500

    private var attachment: Attachment?
    private var readSource: DispatchSourceRead?
    private let readQueue = DispatchQueue(label: "com.corveil.crow.pty-read", qos: .userInteractive)
    /// When true (default), `onOutput`/`onExit` fire on `DispatchQueue.main` —
    /// what the AppKit surface needs. The headless `crowd` daemon has no main
    /// run loop pumping that queue, so it constructs with `false` to receive
    /// callbacks synchronously on `readQueue` and bridge them into its async
    /// WebSocket loop (CROW-581).
    private let deliverOnMain: Bool

    public var onOutput: ((Data) -> Void)?
    public var onExit: ((Int32) -> Void)?

    public init(deliverOnMainQueue: Bool = true) {
        self.deliverOnMain = deliverOnMainQueue
    }

    deinit {
        // The cancel handler closes the master and reaps the child, on
        // `readQueue`. Do NOT `sync` onto that queue to wait for it: `deinit`
        // can run *on* `readQueue`, when the last strong reference is released
        // by a `readQueue.async` block (write/resize/terminate all capture
        // `self`), and `dispatch_sync` onto the current queue traps — the
        // daemon's short-lived PTYs hit this on disconnect. Do not close the
        // master here either: the source may still be watching the descriptor,
        // whose number the next `open` can reuse.
        readSource?.cancel()
    }

    /// `initialSize` is the window size the child sees from its first read.
    /// Without it `openpty` leaves the PTY at 0×0, which tmux treats as 80×24.
    /// For a `tmux attach`, that size reaches the server before the caller can
    /// send a resize (CROW-1403).
    public func start(
        command: String,
        workingDirectory: String?,
        initialSize: (rows: UInt16, cols: UInt16)? = nil
    ) throws {
        guard (attachment?.masterFD ?? -1) < 0 else { return }

        var master: Int32 = 0
        var slave: Int32 = 0
        let opened: Int32
        if let initialSize {
            var win = winsize(ws_row: initialSize.rows, ws_col: initialSize.cols, ws_xpixel: 0, ws_ypixel: 0)
            opened = openpty(&master, &slave, nil, nil, &win)
        } else {
            opened = openpty(&master, &slave, nil, nil, nil)
        }
        guard opened == 0 else {
            throw PTYProcessError.openptyFailed
        }
        // Teardown hangs up by closing the master, which only works if no other
        // child holds a copy. Linux has no CLOEXEC_DEFAULT (below), so without
        // this every process spawned later would inherit one.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

        // Glibc types these as concrete structs (zero-initialized here); Darwin
        // as opaque optional pointers that `_init` allocates.
        #if canImport(Glibc)
        var actions = posix_spawn_file_actions_t()
        #else
        var actions: posix_spawn_file_actions_t?
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            close(master)
            close(slave)
            throw PTYProcessError.spawnFailed(errno)
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_addclose(&actions, master)
        posix_spawn_file_actions_adddup2(&actions, slave, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDERR_FILENO)
        if slave > STDERR_FILENO {
            posix_spawn_file_actions_addclose(&actions, slave)
        }
        if let wd = workingDirectory {
            _ = wd.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) }
        }

        #if canImport(Glibc)
        var attrs = posix_spawnattr_t()
        #else
        var attrs: posix_spawnattr_t?
        #endif
        guard posix_spawnattr_init(&attrs) == 0 else {
            close(master)
            close(slave)
            throw PTYProcessError.spawnFailed(errno)
        }
        defer { posix_spawnattr_destroy(&attrs) }
        // CLOEXEC_DEFAULT closes every descriptor NOT named in `actions` above.
        // Without it, posix_spawn hands the child a copy of the entire fd table
        // as it stood at spawn time — and this child is a cockpit attach client
        // that lives for the whole browser session or app run. A
        // `TmuxController.run()` pipe write end captured that way keeps its pipe
        // from ever reaching EOF, so the reader blocks and the caller wedges for
        // as long as the attach client survives (CROW-874). The explicit dup2s
        // above are exempt from the flag, so the PTY wiring is unaffected.
        //
        // SETSIGMASK starts the child with no signal blocked. It would inherit
        // this thread's mask, and the threads Swift tasks and dispatch run on
        // block most signals. tmux's client then never saw a SIGWINCH, so a
        // resize after the attach did nothing, and only SIGKILL ended it.
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attrs, &noSignals)
        #if canImport(Darwin)
        posix_spawnattr_setflags(
            &attrs, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK))
        #elseif canImport(Glibc)
        // POSIX_SPAWN_SETSID — see linuxPosixSpawnSetsid. Linux has no
        // CLOEXEC_DEFAULT; Foundation opens its own pipes O_CLOEXEC, but a
        // long-lived cockpit-attach child can still inherit unrelated descriptors
        // (CROW-874) — a narrower gap than Darwin, not none.
        guard posix_spawnattr_setflags(&attrs, Int16(PTYProcess.linuxPosixSpawnSetsid | PTYProcess.linuxPosixSpawnSetsigmask)) == 0 else {
            close(master)
            close(slave)
            throw PTYProcessError.spawnFailed(errno)
        }
        #endif

        var envStrings = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        if !envStrings.contains(where: { $0.hasPrefix("TERM=") }) {
            // xterm-256color is present on stock macOS; xterm-kitty terminfo is not.
            envStrings.append("TERM=xterm-256color")
        }
        if !envStrings.contains(where: { $0.hasPrefix("COLORTERM=") }) {
            envStrings.append("COLORTERM=truecolor")
        }
        if !envStrings.contains(where: { $0.hasPrefix("LANG=") }) {
            envStrings.append("LANG=en_US.UTF-8")
        }
        if !envStrings.contains(where: { $0.hasPrefix("LC_CTYPE=") }) {
            envStrings.append("LC_CTYPE=en_US.UTF-8")
        }

        let argv = ["/bin/bash", "-c", command]
        var pid: pid_t = 0
        let spawnResult = argv.withUnsafeMutablePointers { argvPtr in
            envStrings.withUnsafeMutablePointers { envPtr in
                // baseAddress is non-nil (both arrays carry a nil terminator);
                // Darwin's argv/envp params are IUO, Linux's non-optional, so
                // force-unwrap to satisfy both.
                posix_spawn(&pid, "/bin/bash", &actions, &attrs, argvPtr!, envPtr!)
            }
        }

        close(slave)

        if spawnResult != 0 {
            close(master)
            throw PTYProcessError.spawnFailed(spawnResult)
        }

        let attachment = Attachment(masterFD: master, childPID: pid)
        self.attachment = attachment
        startReading(attachment)
    }

    public func resize(rows: UInt16, cols: UInt16) {
        readQueue.async { [rows, cols] in
            guard let masterFD = self.attachment?.masterFD, masterFD >= 0 else { return }
            var win = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
            #if canImport(Glibc)
            // glibc imports the ioctl request as an unsigned long.
            _ = ioctl(masterFD, UInt(TIOCSWINSZ), &win)
            #else
            _ = ioctl(masterFD, TIOCSWINSZ, &win)
            #endif
        }
    }

    /// Ask the child to draw everything again, by telling it the window size
    /// changed when it didn't. For a tmux client that is the full redraw a real
    /// resize gives: attributes, modes and scroll region as well as the screen,
    /// which `refresh-client` leaves out. The pane's program is told nothing.
    public func redraw() {
        readQueue.async {
            guard let attachment = self.attachment, attachment.childPID > 0 else { return }
            kill(attachment.childPID, SIGWINCH)
        }
    }

    public func write(_ data: Data) {
        readQueue.async {
            guard let masterFD = self.attachment?.masterFD, masterFD >= 0 else { return }
            data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                #if canImport(Glibc)
                _ = Glibc.write(masterFD, base, buffer.count)
                #else
                _ = Darwin.write(masterFD, base, buffer.count)
                #endif
            }
        }
    }

    public func write(_ string: String) {
        write(Data(string.utf8))
    }

    /// Hang up: close the master, then end the child, on `readQueue`. Output not
    /// yet delivered is dropped and `onExit` does not fire. Safe to call again.
    public func terminate() {
        readQueue.async {
            // After this returns no read event runs, and the cancel handler
            // (queued behind whatever is already on `readQueue`) does the rest.
            self.readSource?.cancel()
            self.readSource = nil
        }
    }

    private func startReading(_ attachment: Attachment) {
        let source = DispatchSource.makeReadSource(fileDescriptor: attachment.masterFD, queue: readQueue)
        // The only place an attached master is closed: the source is done with
        // the descriptor by now. `attachment` is captured strongly on purpose.
        source.setCancelHandler { attachment.tearDown() }
        source.setEventHandler { [weak self] in
            guard let self, attachment.masterFD >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 65536)
            #if canImport(Glibc)
            let count = Glibc.read(attachment.masterFD, &buffer, buffer.count)
            #else
            let count = Darwin.read(attachment.masterFD, &buffer, buffer.count)
            #endif
            if count > 0 {
                let data = Data(buffer.prefix(count))
                let handler = self.onOutput
                if self.deliverOnMain {
                    DispatchQueue.main.async { handler?(data) }
                } else {
                    handler?(data)
                }
            } else if count == 0 {
                source.cancel()
                self.reapChild(attachment)
            } else {
                let err = errno
                if err == EINTR || err == EAGAIN {
                    return
                }
                source.cancel()
                self.reapChild(attachment)
            }
        }
        source.resume()
        readSource = source
    }

    /// The child hung up first: collect its status and report the exit.
    private func reapChild(_ attachment: Attachment) {
        let pid = attachment.childPID
        guard pid > 0 else { return }
        attachment.childPID = -1
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        let code = Self.decodeExitStatus(status)
        let handler = onExit
        if deliverOnMain {
            DispatchQueue.main.async { handler?(code) }
        } else {
            handler?(code)
        }
    }

    /// Reap a child after SIGTERM without blocking the read queue indefinitely.
    private static func forceReap(_ pid: pid_t) {
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid { return }
        for _ in stride(from: 0, to: killGraceMilliseconds, by: 50) {
            usleep(50_000)
            if waitpid(pid, &status, WNOHANG) == pid { return }
        }
        kill(pid, SIGKILL)
        _ = waitpid(pid, &status, 0)
    }

    private static func decodeExitStatus(_ status: Int32) -> Int32 {
        // Decode wait(2) status without WEXITSTATUS/WTERMSIG macros (unsupported in Swift).
        let lowByte = status & 0xFF
        if lowByte == 0 {
            return (status >> 8) & 0xFF
        }
        if lowByte != 0x7F {
            return 128 + (status & 0x7F)
        }
        return status
    }
}

private extension Array where Element == String {
    func withUnsafeMutablePointers<R>(
        _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> R
    ) -> R {
        let cStrings = map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        var pointers = cStrings.map { UnsafeMutablePointer($0) }
        pointers.append(nil)
        return pointers.withUnsafeMutableBufferPointer { buffer in
            body(buffer.baseAddress)
        }
    }
}
