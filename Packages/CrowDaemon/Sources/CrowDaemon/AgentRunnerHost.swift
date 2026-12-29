#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import CrowIPC
import Foundation

// How crowd starts, watches and talks to a detached runner (crow#1618). The
// supervisor sees only `AgentRunnerHost`; tests give it a fake world.

/// One runner launch: `node <script> --session … --socket … --record …`.
struct AgentRunnerLaunch: Sendable, Equatable {
    var executable: String
    var arguments: [String]
    var environment: [String: String]
    /// Stdout and stderr are appended here; stdin is /dev/null.
    var logPath: String
    var workingDirectory: String
    /// Variables the runner reads from its stdin instead of being started with
    /// them (crow#2042): `ps -E` shows any process of the user, a command the
    /// agent runs included, what a process was started with.
    var secrets: [String: String] = [:]

    /// Tells the runner that ``secrets`` are on its stdin, as one JSON object.
    static let secretsMarker = "CROW_RUNNER_SECRETS"

    /// Moves the variables `names` from ``environment`` to ``secrets``.
    mutating func hide(_ names: [String]) {
        for name in names {
            guard let value = environment.removeValue(forKey: name) else { continue }
            secrets[name] = value
        }
        if !secrets.isEmpty { environment[Self.secretsMarker] = "stdin" }
    }
}

/// A connection to a runner's socket. Frames are JSON objects, one per line.
protocol AgentRunnerConnection: AnyObject, Sendable {
    /// What the runner sends, in order. Finishes when the connection closes.
    var frames: AsyncStream<[String: JSONValue]> { get }
    func send(_ frame: [String: JSONValue]) throws
    func close()
}

/// What crowd needs from the OS to run runners.
protocol AgentRunnerHost: Sendable {
    /// Start a runner in its own session. `onExit` gets its wait status once
    /// it exits, while this crowd is up (crowd reaps it).
    func launch(_ launch: AgentRunnerLaunch, onExit: @escaping @Sendable (Int32) -> Void) throws -> Int32
    /// Connect to a runner's socket. Throws when nothing listens there.
    func connect(_ socketPath: String) throws -> any AgentRunnerConnection
    func isAlive(_ pid: Int32) -> Bool
    func startTime(_ pid: Int32) -> UInt64?
    func signalGroup(_ pid: Int32, _ signal: Int32)
    /// The children of `pid` that lead their own process group: a runner's
    /// `claude` (its watcher's group).
    func childGroupLeaders(of pid: Int32) -> [Int32]
}

enum AgentRunnerHostError: Error, LocalizedError {
    case spawn(String)
    case connect(String)
    case send(String)

    var errorDescription: String? {
        switch self {
        case .spawn(let why), .connect(let why), .send(let why): why
        }
    }
}

/// The real thing: `posix_spawn` and Unix sockets.
final class LiveAgentRunnerHost: AgentRunnerHost, @unchecked Sendable {
    private let lock = NSLock()
    private let environment: [String: String]
    private let findExecutable: @Sendable (String) -> String?
    private let log: @Sendable (String) -> Void
    /// Linux under systemd: nil until the first launch decides.
    private var systemdRun: String??
    /// Runners this image launched and reaps (`reap`), until they exit.
    private var launched: Set<Int32> = []

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        findExecutable: @escaping @Sendable (String) -> String?,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.environment = environment
        self.findExecutable = findExecutable
        self.log = log
    }

    /// A runner crowd started before re-exec'ing itself (`run-setup`) is
    /// still crowd's child, but the new image doesn't reap it. Once it exits
    /// it would linger as a zombie that `kill(pid, 0)` reports alive, so its
    /// exit is collected here. For a pid that isn't crowd's child, this
    /// `waitpid` just fails with ECHILD.
    func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if !lock.withLock({ launched.contains(pid) }) {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid { return false }
        }
        return AgentRunnerProcesses.isAlive(pid)
    }

    func startTime(_ pid: Int32) -> UInt64? { AgentRunnerProcesses.startTime(pid) }
    func signalGroup(_ pid: Int32, _ signal: Int32) { AgentRunnerProcesses.signalGroup(pid, signal) }
    func childGroupLeaders(of pid: Int32) -> [Int32] { AgentRunnerProcesses.childGroupLeaders(of: pid) }

    func connect(_ socketPath: String) throws -> any AgentRunnerConnection {
        try UnixAgentRunnerConnection.connect(socketPath)
    }

    // MARK: Launch

    func launch(_ launch: AgentRunnerLaunch, onExit: @escaping @Sendable (Int32) -> Void) throws -> Int32 {
        var argv = [launch.executable] + launch.arguments
        var executable = launch.executable
        if let systemdRun = systemdRunPath() {
            // Its own scope, so stopping crowd's unit (KillMode=control-group)
            // leaves the runner alone. `--scope` execs the command in place:
            // the pid is the runner's.
            argv = [systemdRun, "--user", "--scope", "--collect", "--quiet", "--"] + argv
            executable = systemdRun
        }
        let pid = try Self.spawn(
            executable: executable, argv: argv, environment: launch.environment,
            logPath: launch.logPath, workingDirectory: launch.workingDirectory, secrets: launch.secrets)
        lock.withLock { _ = launched.insert(pid) }
        Self.reap(pid) { [weak self] status in
            self?.lock.withLock { _ = self?.launched.remove(pid) }
            onExit(status)
        }
        return pid
    }

    /// `systemd-run`, when crowd runs under systemd (`INVOCATION_ID`) and a
    /// user scope can be made. Otherwise the runner stays in crowd's cgroup,
    /// and a unit whose KillMode is `control-group` stops it with crowd:
    /// set `KillMode=process`, or `CROW_AGENT_RUNNER_SYSTEMD=0` to skip this.
    private func systemdRunPath() -> String? {
        #if os(Linux)
        lock.lock()
        if let decided = systemdRun {
            lock.unlock()
            return decided
        }
        lock.unlock()
        var decided: String?
        if environment["INVOCATION_ID"] != nil, environment["CROW_AGENT_RUNNER_SYSTEMD"] != "0",
           let path = findExecutable("systemd-run") {
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: path)
            probe.arguments = ["--user", "--scope", "--collect", "--quiet", "--", "true"]
            probe.standardInput = FileHandle.nullDevice
            probe.standardOutput = FileHandle.nullDevice
            probe.standardError = FileHandle.nullDevice
            if (try? probe.run()) != nil {
                probe.waitUntilExit()
                if probe.terminationStatus == 0 { decided = path }
            }
            log(decided != nil
                ? "agent runners start in their own systemd user scope"
                : "WARNING: systemd-run --user --scope failed; agent runners stay in crowd's cgroup "
                    + "(a unit with KillMode=control-group stops them with crowd)")
        }
        lock.lock()
        systemdRun = .some(decided)
        lock.unlock()
        return decided
        #else
        return nil
        #endif
    }

    #if canImport(Glibc)
    /// glibc's `<spawn.h>` values. Swift's Glibc module doesn't import
    /// `POSIX_SPAWN_SETSID` (a GNU extension; see `PTYProcess`).
    private static let spawnSetSigDef: Int16 = 0x04
    private static let spawnSetSigMask: Int16 = 0x08
    private static let spawnSetSID: Int16 = 0x80
    #endif

    static func spawn(
        executable: String, argv: [String], environment: [String: String], logPath: String, workingDirectory: String,
        secrets: [String: String] = [:]
    ) throws -> Int32 {
        let stdin = secrets.isEmpty ? nil : try secretsPipe(secrets)
        defer { if let stdin { close(stdin) } }
        #if canImport(Glibc)
        var actions = posix_spawn_file_actions_t()
        var attrs = posix_spawnattr_t()
        #else
        var actions: posix_spawn_file_actions_t?
        var attrs: posix_spawnattr_t?
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw AgentRunnerHostError.spawn("posix_spawn_file_actions_init failed") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attrs) == 0 else { throw AgentRunnerHostError.spawn("posix_spawnattr_init failed") }
        defer { posix_spawnattr_destroy(&attrs) }

        if let stdin {
            posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        #if os(Linux)
        // No CLOEXEC_DEFAULT on Linux: close what crowd has open (its store
        // lock among them), or the runner would hold it for its whole life.
        // A descriptor closed meanwhile is fine: glibc ignores EBADF here.
        for fd in openDescriptors() where fd > 2 {
            posix_spawn_file_actions_addclose(&actions, fd)
        }
        #endif
        posix_spawn_file_actions_addopen(&actions, 1, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        _ = workingDirectory.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) }

        // A runner must get SIGTERM even if the spawning thread blocks it, and
        // must not inherit crowd's SIGPIPE ignore.
        var empty = sigset_t()
        sigemptyset(&empty)
        posix_spawnattr_setsigmask(&attrs, &empty)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in [SIGTERM, SIGINT, SIGHUP, SIGPIPE, SIGQUIT, SIGCHLD] { sigaddset(&defaults, sig) }
        posix_spawnattr_setsigdefault(&attrs, &defaults)
        #if canImport(Darwin)
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        posix_spawnattr_setflags(&attrs, Int16(flags))
        #else
        posix_spawnattr_setflags(&attrs, spawnSetSID | spawnSetSigMask | spawnSetSigDef)
        #endif

        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var pid: pid_t = 0
        let rc = argv.withCStringArray { argvPtr in
            envStrings.withCStringArray { envPtr in
                posix_spawn(&pid, executable, &actions, &attrs, argvPtr!, envPtr!)
            }
        }
        guard rc == 0 else {
            throw AgentRunnerHostError.spawn("Can't start \(executable): \(String(cString: strerror(rc)))")
        }
        return pid
    }

    /// The reading end of a pipe that holds `secrets` as JSON, its other end
    /// closed. It is written before anything reads it, so it has to fit in the
    /// smallest buffer a pipe gets, a page.
    private static func secretsPipe(_ secrets: [String: String]) throws -> Int32 {
        let json = try JSONEncoder().encode(secrets)
        guard json.count <= 4096 else { throw AgentRunnerHostError.spawn("The runner's secrets are too long.") }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw AgentRunnerHostError.spawn("pipe failed: \(String(cString: strerror(errno)))") }
        // Neither end is another child's to inherit.
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        let written = json.withUnsafeBytes { write(fds[1], $0.baseAddress, $0.count) }
        close(fds[1])
        guard written == json.count else {
            close(fds[0])
            throw AgentRunnerHostError.spawn("Couldn't hand the runner its secrets.")
        }
        return fds[0]
    }

    #if os(Linux)
    private static func openDescriptors() -> [Int32] {
        ((try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []).compactMap { Int32($0) }
    }
    #endif

    private static let reapQueue = DispatchQueue(label: "crowd.agent-runner.reap")

    /// Collect the runner's exit while crowd is up, so it never lingers as a
    /// zombie. A runner crowd didn't start (one it reattached to) isn't its
    /// child: its parent reaps it.
    static func reap(_ pid: Int32, onExit: @escaping @Sendable (Int32) -> Void) {
        #if canImport(Darwin)
        let fired = AtomicFlag()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: reapQueue)
        let collect: @Sendable () -> Void = {
            var status: Int32 = 0
            let r = waitpid(pid, &status, WNOHANG)
            guard r == pid || (r < 0 && errno == ECHILD) else { return }
            guard fired.set() else { return }
            source.cancel()
            onExit(status)
        }
        source.setEventHandler(handler: collect)
        source.resume()
        // An exit before the source was armed has already happened.
        reapQueue.async(execute: collect)
        #else
        Thread.detachNewThread {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            onExit(status)
        }
        #endif
    }
}

/// Splits a byte stream into lines: a runner's socket, and its journal file.
/// Fed by one reader at a time.
final class AgentSDKLineSplitter: @unchecked Sendable {
    private var buffer = Data()

    /// Bytes held after the last newline: a caller caps line length with it.
    var pendingByteCount: Int { buffer.count }

    func feed(_ chunk: Data) -> [String] {
        buffer.append(chunk)
        var lines: [String] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty { lines.append(line) }
        }
        return lines
    }

    /// Whatever followed the last newline, at EOF.
    func flush() -> String? {
        defer { buffer.removeAll() }
        guard !buffer.isEmpty, let rest = String(data: buffer, encoding: .utf8), !rest.isEmpty else { return nil }
        return rest
    }
}

/// Set once.
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    /// True for the first caller only.
    func set() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}

private extension Array where Element == String {
    /// `argv`-style: NUL-terminated C strings, then a nil.
    func withCStringArray<R>(_ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> R) -> R {
        var pointers: [UnsafeMutablePointer<CChar>?] = map { strdup($0) }
        pointers.append(nil)
        defer { for p in pointers { free(p) } }
        return pointers.withUnsafeMutableBufferPointer { body($0.baseAddress) }
    }
}

#if canImport(Glibc)
private let sysConnect = Glibc.connect
private let sysClose = Glibc.close
#else
private let sysConnect = Darwin.connect
private let sysClose = Darwin.close
#endif

/// A client connection to a runner's Unix socket. The descriptor is
/// close-on-exec, so a re-exec'd crowd, or anything it starts, never holds it.
final class UnixAgentRunnerConnection: AgentRunnerConnection, @unchecked Sendable {
    /// The longest line accepted from a runner.
    static let maxLineBytes = 16 * 1024 * 1024

    let frames: AsyncStream<[String: JSONValue]>
    private let continuation: AsyncStream<[String: JSONValue]>.Continuation
    private let fd: Int32
    private let queue = DispatchQueue(label: "crowd.agent-runner.socket")
    private let writer: SocketWriter
    private var source: DispatchSourceRead?
    private let closed = AtomicFlag()

    private init(fd: Int32) {
        self.fd = fd
        writer = SocketWriter(fd: fd)
        (frames, continuation) = AsyncStream.makeStream(of: [String: JSONValue].self)
    }

    static func connect(_ path: String) throws -> UnixAgentRunnerConnection {
        try AgentRunnerDirectory.checkSocketPath(path)
        #if canImport(Glibc)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw AgentRunnerHostError.connect("socket(): \(String(cString: strerror(errno)))") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sysConnect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let why = String(cString: strerror(errno))
            _ = sysClose(fd)
            throw AgentRunnerHostError.connect("Can't connect to \(path): \(why)")
        }
        let connection = UnixAgentRunnerConnection(fd: fd)
        connection.startReading()
        return connection
    }

    private func startReading() {
        let splitter = AgentSDKLineSplitter()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let fd = self.fd
        let continuation = self.continuation
        source.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 && (errno == EINTR || errno == EAGAIN) { return }
            if n <= 0 {
                self?.close()
                return
            }
            for line in splitter.feed(Data(buffer[0..<n])) {
                if let frame = try? JSONDecoder().decode([String: JSONValue].self, from: Data(line.utf8)) {
                    continuation.yield(frame)
                }
            }
            if splitter.pendingByteCount > Self.maxLineBytes { self?.close() }
        }
        let writer = self.writer
        source.setCancelHandler {
            continuation.finish()
            // After any write queued before it.
            writer.closeDescriptor()
        }
        self.source = source
        source.resume()
    }

    /// Queues the frame and returns: the write happens on the connection's
    /// writer queue, so a runner that stops reading never blocks the caller
    /// (the supervisor actor). A failed write closes the connection.
    func send(_ frame: [String: JSONValue]) throws {
        guard !closed.isSet else { throw AgentRunnerHostError.send("The runner connection is closed.") }
        var data = try JSONEncoder().encode(frame)
        data.append(0x0A)
        writer.write(data) { [weak self] in self?.close() }
    }

    func close() {
        guard closed.set() else { return }
        // Wakes the read source and any blocked write; the source's cancel
        // handler has the writer close the descriptor.
        shutdown(fd, Int32(SHUT_RDWR))
        // Through `self`: Linux's Dispatch doesn't mark its sources Sendable.
        queue.async { self.source?.cancel() }
    }
}

/// One connection's writes, in order, off the caller's thread. The
/// descriptor is closed on the same queue, so no write ever lands on a
/// closed (or reused) descriptor number.
private final class SocketWriter: @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "crowd.agent-runner.socket.write")
    /// Touched only on `queue`.
    private var descriptorClosed = false

    init(fd: Int32) { self.fd = fd }

    func write(_ data: Data, onFailure: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard !descriptorClosed else { return }
            if !writeAll(data) { onFailure() }
        }
    }

    func closeDescriptor() {
        queue.async { [self] in
            descriptorClosed = true
            _ = sysClose(fd)
        }
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                #if canImport(Glibc)
                let n = Glibc.send(fd, raw.baseAddress! + offset, raw.count - offset, Int32(MSG_NOSIGNAL))
                #else
                let n = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                #endif
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }
}
