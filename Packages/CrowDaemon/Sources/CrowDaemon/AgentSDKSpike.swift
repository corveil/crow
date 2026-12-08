import CrowCore
import CrowIPC
import Foundation

// THROWAWAY SPIKE (CROW-1524, ADR 0033). Delete this file, its RPC handlers
// and `chat-sdk.js` together when the spike ends (#1632). The sidecar itself
// is no longer the spike's: it lives in `Packages/CrowDaemon/agent-runtime/`
// and ships inside crowd as the Agent SDK runtime bundle (crow#1615).
//
// One Crow session's chat turns run on the Claude Agent SDK instead of the tmux
// terminal: crowd supervises a Node sidecar per session and speaks NDJSON to it
// over stdio. The sidecar already translates SDK messages into Web Chat's event
// vocabulary, so crowd only numbers the lines, keeps them for late readers
// (`get-sdk-chat-events`), pushes them to browsers as `sdk-chat-event`
// notifications, and forwards the operator's input. Before any of that, it
// reads the sidecar's `hello` line and refuses a sidecar that speaks another
// protocol (`AgentRuntimeHandshake`).
//
// Off unless crowd starts with `CROW_AGENT_SDK_SPIKE` set: `bundled` runs the
// shipped bundle; a path runs a source checkout of the sidecar. No config
// field: nothing to migrate or clean up when the spike is deleted.

/// Where the sidecar is and what runs it. Nil (spike off) unless the env var is set.
struct AgentSDKSpikeConfig: Sendable, Equatable {
    static let envKey = "CROW_AGENT_SDK_SPIKE"
    static let nodeEnvKey = AgentRuntimeHost.nodeEnvKey
    /// `CROW_AGENT_SDK_SPIKE=bundled`: run the Agent SDK runtime bundle crowd ships.
    static let bundledValue = "bundled"

    var sidecarScript: String
    var nodePath: String
    /// The operator's own `claude` (the Claude agent's `launchBinary()`, so
    /// `defaults.binaries` applies), always passed as `--claude`: the bundle
    /// has no Claude Code of its own.
    var claudePath: String
    /// The protocol the sidecar must say hello with: the bundle's
    /// `versions.json`, or this crowd's own for a source checkout.
    var expectedProtocol: Int = AgentRuntimeBundle.protocolVersion

    /// Resolves the config, or explains in `problem` why the spike stays off.
    static func resolve(
        env: [String: String],
        findExecutable: (String) -> String?,
        findClaude: () -> String?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        loadBundle: (() -> Result<AgentRuntimeBundle, AgentRuntimeBundle.LoadError>)? = nil
    ) -> (config: AgentSDKSpikeConfig?, problem: String?) {
        guard let raw = env[envKey]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return (nil, nil)
        }
        let script: String
        var expectedProtocol = AgentRuntimeBundle.protocolVersion
        if raw == bundledValue {
            switch (loadBundle ?? { AgentRuntimeBundle.load(env: env) })() {
            case .failure(let error):
                return (nil, "\(envKey)=\(bundledValue), but \(error.description)")
            case .success(let bundle):
                if let problem = bundle.problem { return (nil, "\(envKey)=\(bundledValue), but \(problem)") }
                script = bundle.script.path
                expectedProtocol = bundle.versions.protocolVersion
            }
        } else {
            script = raw.hasSuffix(".mjs") ? raw : (raw as NSString).appendingPathComponent("sidecar.mjs")
            guard fileExists(script) else {
                return (nil, "\(envKey) is set but \(script) does not exist")
            }
        }
        guard let node = AgentRuntimeHost.nodeBinary(env: env, findExecutable: findExecutable) else {
            return (nil, "\(envKey) is set but no `node` was found (set \(nodeEnvKey))")
        }
        // The bundle is built without the SDK's per-platform Claude Code, so
        // the operator's `claude` is the only one there is. Refuse here rather
        // than fail on the first message.
        guard let claude = findClaude() else {
            return (nil, "\(envKey) is set but Claude Code (`claude`) was not found")
        }
        return (AgentSDKSpikeConfig(
            sidecarScript: script, nodePath: node, claudePath: claude, expectedProtocol: expectedProtocol), nil)
    }
}

/// What one sidecar is started with.
struct AgentSDKSidecarLaunch: Sendable, Equatable {
    var sessionID: UUID
    var cwd: String
    /// The SDK conversation to continue (`--resume`), after a stop or crash.
    var resume: String?
    /// The child's environment (`AgentRuntimeEnvironment`). Empty: the
    /// login-shell environment alone. Never logged.
    var environment: [String: String] = [:]
}

/// Output of a running sidecar, in order: its stdout lines, then its exit.
enum AgentSDKSidecarOutput: Sendable, Equatable {
    case line(String)
    case exit(Int32)
}

/// A running sidecar. `send` writes one line to its stdin.
protocol AgentSDKSidecarHandle: Sendable {
    func send(_ line: String) throws
    /// Close stdin (the sidecar shuts down on EOF), then terminate it.
    func stop()
    /// Wait until the process has exited, terminating it after `timeout`.
    func waitForExit(timeout: Duration) async
    /// Kill it now: a sidecar crowd refused at the handshake gets no grace.
    func forceStop()
}

/// Starts a sidecar. Injected so tests never spawn a process.
typealias AgentSDKSidecarLauncher = @Sendable (AgentSDKSidecarLaunch) throws
    -> (AgentSDKSidecarHandle, AsyncStream<AgentSDKSidecarOutput>)

enum AgentSDKSpikeError: Error, LocalizedError, Equatable {
    case notRunning
    case notPending(String)
    case badCommand(String)
    /// The sidecar failed the handshake and was killed.
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .notRunning: "The SDK conversation isn't running. Send a message to start it."
        case .notPending(let id): "Request \(id) isn't waiting for an answer any more."
        case .badCommand(let why): why
        case .refused(let why): why
        }
    }
}

/// The per-session sidecars and their event logs.
actor AgentSDKSpike {
    /// One session's SDK conversation as crowd sees it.
    struct Log: Sendable {
        /// Numbered events (`seq` set), oldest first. `delta` events are pushed
        /// live but never kept: the `assistant` event that follows carries the
        /// whole text.
        var events: [JSONValue] = []
        var lastSeq = 0
        /// Permission and question requests still waiting on the operator.
        var pending: Set<String> = []
        var sdkSessionID: String?
        var running = false
    }

    struct Page: Sendable, Equatable {
        var events: [JSONValue]
        var cursor: Int
        var running: Bool
        var sdkSessionID: String?
        var pending: [String]
        /// The log was trimmed past the client's cursor: start over.
        var reset: Bool
    }

    static let maxEvents = 2_000
    static let pushMethod = "sdk-chat-event"

    let config: AgentSDKSpikeConfig?
    private let launcher: AgentSDKSidecarLauncher
    /// Frames for the browsers, drained in order by one task: a `Task` per
    /// frame could reorder two deltas.
    private let pushes: AsyncStream<String>.Continuation
    private var logs: [UUID: Log] = [:]
    private var handles: [UUID: AgentSDKSidecarHandle] = [:]
    /// Bumped per launch and per End, so a stopped or dead sidecar's late
    /// output can't land in its successor's log.
    private var generations: [UUID: Int] = [:]
    /// Sidecars ended but maybe not yet exited. The next start for the session
    /// waits for its exit, so two CLIs never write one SDK transcript.
    private var stopping: [UUID: AgentSDKSidecarHandle] = [:]
    private var reaper: Task<Void, Never>?
    static let exitWait: Duration = .seconds(8)

    /// The handshake of a sidecar being started: crowd reads its first line
    /// before sending it anything.
    private enum Hello {
        case waiting(generation: Int)
        case accepted
        case refused(String)
    }
    private var hellos: [UUID: Hello] = [:]
    private let helloTimeout: Duration

    init(
        config: AgentSDKSpikeConfig?,
        launcher: @escaping AgentSDKSidecarLauncher,
        push: @escaping @Sendable (String) async -> Void,
        helloTimeout: Duration = AgentRuntimeHandshake.timeout
    ) {
        self.config = config
        self.launcher = launcher
        self.helloTimeout = helloTimeout
        let (frames, pushes) = AsyncStream<String>.makeStream()
        self.pushes = pushes
        Task {
            for await frame in frames { await push(frame) }
        }
    }

    var enabled: Bool { config != nil }

    func page(session: UUID, after cursor: Int?) -> Page {
        let log = logs[session] ?? Log()
        let first = log.events.first.flatMap { Self.seq(of: $0) } ?? (log.lastSeq + 1)
        // A cursor older than what's kept (or from a crowd that restarted)
        // can't be continued: send everything kept and say so.
        let reset = cursor == nil || cursor! < first - 1 || cursor! > log.lastSeq
        let events = reset ? log.events : log.events.filter { (Self.seq(of: $0) ?? 0) > cursor! }
        return Page(
            events: events, cursor: log.lastSeq, running: log.running,
            sdkSessionID: log.sdkSessionID, pending: log.pending.sorted(), reset: reset)
    }

    /// One `sdk-chat-input` command. `cwd` and `environment` are only used to
    /// start the sidecar.
    func input(
        session: UUID, cwd: String, environment: [String: String] = [:], command: [String: JSONValue]
    ) async throws {
        guard enabled else { throw AgentSDKSpikeError.badCommand("The Agent SDK spike is off.") }
        let op = command["op"]?.stringValue ?? ""
        var line: [String: JSONValue] = ["op": .string(op)]
        switch op {
        case "message":
            guard let text = command["text"]?.stringValue,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentSDKSpikeError.badCommand("text required")
            }
            line["text"] = .string(text)
            if handles[session] == nil { try await start(session: session, cwd: cwd, environment: environment) }
        case "respond":
            guard let id = command["request_id"]?.stringValue, !id.isEmpty else {
                throw AgentSDKSpikeError.badCommand("request_id required")
            }
            guard handles[session] != nil else { throw AgentSDKSpikeError.notRunning }
            guard logs[session]?.pending.contains(id) == true else { throw AgentSDKSpikeError.notPending(id) }
            let behavior = command["behavior"]?.stringValue ?? ""
            guard behavior == "allow" || behavior == "deny" else {
                throw AgentSDKSpikeError.badCommand("behavior must be allow or deny")
            }
            line["request_id"] = .string(id)
            line["behavior"] = .string(behavior)
            if let m = command["message"]?.stringValue { line["message"] = .string(m) }
            if let a = command["answers"] {
                guard case .object = a else { throw AgentSDKSpikeError.badCommand("answers must be an object") }
                line["answers"] = a
            }
        case "interrupt":
            guard handles[session] != nil else { throw AgentSDKSpikeError.notRunning }
        case "stop":
            guard handles[session] != nil else { throw AgentSDKSpikeError.notRunning }
            end(session, reason: "ended")
            return
        default:
            throw AgentSDKSpikeError.badCommand("unknown op \(op)")
        }
        guard let handle = handles[session] else { throw AgentSDKSpikeError.notRunning }
        try handle.send(Self.encode(.object(line)))
    }

    private func start(session: UUID, cwd: String, environment: [String: String]) async throws {
        // After End, the old sidecar may still be closing its `claude` (it
        // waits for the query to finish). Resuming the same SDK session before
        // it exits would put two CLIs on one transcript. `sdk-chat-input` is
        // laned per session, so no second start can slip in during the wait.
        if let old = stopping.removeValue(forKey: session) {
            await old.waitForExit(timeout: Self.exitWait)
        }
        guard handles[session] == nil else { return }
        let resume = logs[session]?.sdkSessionID
        let (handle, output) = try launcher(AgentSDKSidecarLaunch(
            sessionID: session, cwd: cwd, resume: resume, environment: environment))
        let generation = (generations[session] ?? 0) + 1
        generations[session] = generation
        handles[session] = handle
        hellos[session] = .waiting(generation: generation)
        logs[session, default: Log()].running = true
        Task { [weak self] in
            for await item in output {
                guard let self else { return }
                switch item {
                case .line(let text): await self.ingest(session: session, generation: generation, line: text)
                case .exit(let status): await self.exited(session: session, generation: generation, status: status)
                }
            }
        }
        try await awaitHello(session: session, generation: generation, handle: handle)
        if let resume {
            append(session, ["kind": .string("notice"), "text": .string("Resuming SDK conversation \(resume).")])
        }
    }

    /// Wait for the sidecar's `hello`. Nothing is sent before it arrives; a
    /// sidecar that speaks another protocol, says something else first, exits
    /// or stays silent is killed and the start fails.
    private func awaitHello(session: UUID, generation: Int, handle: AgentSDKSidecarHandle) async throws {
        let deadline = ContinuousClock.now + helloTimeout
        while true {
            // Ended while we waited (the session closed): its lines are dropped,
            // so no hello will come; `end` already stopped it and said so.
            guard generations[session] == generation else {
                hellos[session] = nil
                throw AgentSDKSpikeError.notRunning
            }
            switch hellos[session] {
            case .accepted?:
                hellos[session] = nil
                return
            case .refused(let why)?:
                refuse(session, generation: generation, handle: handle, reason: why)
                throw AgentSDKSpikeError.refused(why)
            case .waiting?, nil:
                break
            }
            if ContinuousClock.now >= deadline {
                let why = "The Agent SDK runtime didn't say hello within \(helloTimeout.components.seconds) s."
                refuse(session, generation: generation, handle: handle, reason: why)
                throw AgentSDKSpikeError.refused(why)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func refuse(_ session: UUID, generation: Int, handle: AgentSDKSidecarHandle, reason: String) {
        hellos[session] = nil
        handle.forceStop()
        CrowLog.info("[AgentSDKSpike] \(session.uuidString.prefix(8)) refused the sidecar: \(reason)")
        if generations[session] == generation {
            // Anything it still prints, and its exit, belong to no one now.
            generations[session] = generation + 1
            handles[session] = nil
            logs[session, default: Log()].running = false
            logs[session]?.pending.removeAll()
        }
        append(session, ["kind": .string("notice"), "text": .string(reason), "is_error": .bool(true)])
    }

    /// One stdout line from the sidecar.
    func ingest(session: UUID, generation: Int, line: String) {
        guard generations[session] == generation else { return }
        // The first line is the handshake, not a chat event.
        if case .waiting(let waiting)? = hellos[session], waiting == generation {
            let expected = config?.expectedProtocol ?? AgentRuntimeBundle.protocolVersion
            switch AgentRuntimeHandshake.check(firstLine: line, expectedProtocol: expected) {
            case .accepted(let hello):
                hellos[session] = .accepted
                CrowLog.info("[AgentSDKSpike] \(session.uuidString.prefix(8)) hello: protocol \(hello.protocolVersion), "
                    + "SDK \(hello.sdkVersion ?? "?"), Node \(hello.nodeVersion ?? "?")")
            case .refused(let why):
                hellos[session] = .refused(why)
            }
            return
        }
        guard let data = line.data(using: .utf8),
              case .object(var event)? = try? JSONDecoder().decode(JSONValue.self, from: data),
              let kind = event["kind"]?.stringValue else { return }
        var log = logs[session, default: Log()]
        switch kind {
        case "delta":
            // Pushed, not kept. Tagged with the last kept seq so a client can
            // tell which bubble it continues.
            event["seq"] = .int(log.lastSeq)
            pushes.yield(Self.frame(session: session, event: .object(event)))
            return
        case "ready":
            if let id = event["sdk_session_id"]?.stringValue { log.sdkSessionID = id }
        case "permission", "question":
            if let id = event["request_id"]?.stringValue { log.pending.insert(id) }
        case "resolved":
            if let id = event["request_id"]?.stringValue { log.pending.remove(id) }
        case "command_error":
            event["kind"] = .string("notice")
            event["is_error"] = .bool(true)
        default:
            break
        }
        logs[session] = log
        append(session, event)
    }

    /// End a session's sidecar now, without waiting for the process to exit.
    /// The generation moves on, so anything the old sidecar still prints
    /// (its last `resolved`, its exit) is dropped; nothing it asked stays
    /// answerable; and browsers get `stopped` at once, which closes their
    /// cards. Together with per-sidecar request ids, an answer can only reach
    /// the request its card was drawn for (review of #1525).
    private func end(_ session: UUID, reason: String) {
        guard let handle = handles.removeValue(forKey: session) else { return }
        generations[session, default: 0] += 1
        handle.stop()
        stopping[session] = handle
        logs[session, default: Log()].running = false
        logs[session]?.pending.removeAll()
        append(session, ["kind": .string("stopped"), "reason": .string(reason)])
    }

    /// Stop the sidecars of sessions that may no longer run one (deleted,
    /// completed, archived), and forget the logs of sessions that are gone.
    func prune(running live: Set<UUID>, existing: Set<UUID>) {
        for id in Array(handles.keys) where !live.contains(id) { end(id, reason: "session closed") }
        for id in Array(logs.keys) where !existing.contains(id) && handles[id] == nil {
            logs[id] = nil
            generations[id] = nil
        }
    }

    func exited(session: UUID, generation: Int, status: Int32) {
        guard generations[session] == generation else { return }
        if case .waiting(let waiting)? = hellos[session], waiting == generation {
            // `awaitHello` reports it and cleans up.
            hellos[session] = .refused("The Agent SDK runtime exited (status \(status)) before it said hello.")
            return
        }
        stopping[session] = nil
        handles[session] = nil
        logs[session, default: Log()].running = false
        logs[session]?.pending.removeAll()
        append(session, ["kind": .string("stopped"), "status": .int(Int(status))])
    }

    /// Number, keep and push one event.
    private func append(_ session: UUID, _ event: [String: JSONValue]) {
        var log = logs[session, default: Log()]
        log.lastSeq += 1
        var numbered = event
        numbered["seq"] = .int(log.lastSeq)
        log.events.append(.object(numbered))
        if log.events.count > Self.maxEvents { log.events.removeFirst(log.events.count - Self.maxEvents) }
        logs[session] = log
        pushes.yield(Self.frame(session: session, event: .object(numbered)))
    }

    /// Stop every sidecar (daemon shutdown).
    func stopAll() {
        for id in Array(handles.keys) { end(id, reason: "crowd stopped") }
    }

    /// Every 30 seconds, stop the sidecars of sessions that no longer exist or
    /// were completed or archived. `sessions` reads the live session list.
    func startReaper(
        every interval: Duration = .seconds(30),
        sessions: @escaping @Sendable () async -> (running: Set<UUID>, existing: Set<UUID>)
    ) {
        guard reaper == nil else { return }
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                let current = await sessions()
                await self?.prune(running: current.running, existing: current.existing)
            }
        }
    }

    static func seq(of event: JSONValue) -> Int? {
        event.objectValue?["seq"]?.intValue
    }

    static func encode(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    /// The `/rpc` WebSocket notification for one event (no `id`, like `changed`).
    static func frame(session: UUID, event: JSONValue) -> String {
        encode(.object([
            "jsonrpc": .string("2.0"),
            "method": .string(pushMethod),
            "params": .object(["session_id": .string(session.uuidString), "event": event]),
        ]))
    }
}

// MARK: - The real process

/// Splits a byte stream into lines. Fed by one readability handler, which
/// FileHandle calls serially.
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

/// A `node agent-runtime.mjs` (or a source `sidecar.mjs`) child. Stdout is split into lines and yielded in
/// order; the exit is yielded only after stdout reaches EOF, so no line is
/// lost to a race with the termination handler.
final class AgentSDKProcessSidecar: AgentSDKSidecarHandle, @unchecked Sendable {
    private let process: Process
    private let stdin: FileHandle
    private let lock = NSLock()

    private init(process: Process, stdin: FileHandle) {
        self.process = process
        self.stdin = stdin
    }

    static func launcher(config: AgentSDKSpikeConfig) -> AgentSDKSidecarLauncher {
        { launch in try start(config: config, launch: launch) }
    }

    static func arguments(config: AgentSDKSpikeConfig, launch: AgentSDKSidecarLaunch) -> [String] {
        var args = [config.sidecarScript, "--cwd", launch.cwd, "--claude", config.claudePath]
        if let resume = launch.resume { args += ["--resume", resume] }
        return args
    }

    static func start(
        config: AgentSDKSpikeConfig, launch: AgentSDKSidecarLaunch
    ) throws -> (AgentSDKSidecarHandle, AsyncStream<AgentSDKSidecarOutput>) {
        // Normally already ignored by SocketServer.start, but a dev crowd that
        // skips the socket (another instance holds it) never calls that. A
        // write to a dead sidecar must throw EPIPE, not kill crowd.
        _ = signal(SIGPIPE, SIG_IGN)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: config.nodePath)
        process.arguments = arguments(config: config, launch: launch)
        process.currentDirectoryURL = URL(fileURLWithPath: launch.cwd)
        // The terminal launch's environment (`AgentRuntimeEnvironment`): the
        // login-shell PATH, the Crow session variables, OTEL and the gateway rule.
        process.environment = launch.environment.isEmpty ? ShellEnvironment.shared.env : launch.environment
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        let sidecar = AgentSDKProcessSidecar(process: process, stdin: inPipe.fileHandleForWriting)

        let (stream, continuation) = AsyncStream<AgentSDKSidecarOutput>.makeStream()
        let tag = "[AgentSDKSpike] \(launch.sessionID.uuidString.prefix(8))"
        let splitter = AgentSDKLineSplitter()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                if let rest = splitter.flush() { continuation.yield(.line(rest)) }
                continuation.yield(.exit(sidecar.waitForExit()))
                continuation.finish()
                return
            }
            for line in splitter.feed(chunk) { continuation.yield(.line(line)) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            if let s = String(data: chunk, encoding: .utf8) {
                CrowLog.info("\(tag) stderr: \(s.prefix(500))")
            }
        }
        try process.run()
        CrowLog.info("\(tag) started sidecar pid \(process.processIdentifier) in \(launch.cwd)")
        return (sidecar, stream)
    }

    fileprivate func waitForExit() -> Int32 {
        process.waitUntilExit()
        return process.terminationStatus
    }

    func waitForExit(timeout: Duration) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while process.isRunning && clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard process.isRunning else { return }
        process.terminate() // SIGTERM: the sidecar closes its query and exits
        for _ in 0..<40 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
    }

    func send(_ line: String) throws {
        lock.lock()
        defer { lock.unlock() }
        // SIGPIPE is ignored daemon-wide (SocketServer.start), so a dead child
        // surfaces here as a thrown EPIPE rather than killing crowd.
        try stdin.write(contentsOf: Data((line + "\n").utf8))
    }

    func forceStop() {
        lock.lock()
        try? stdin.close()
        lock.unlock()
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    func stop() {
        lock.lock()
        try? stdin.close()
        lock.unlock()
        // The sidecar exits on stdin EOF; this is the backstop.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [self] in
            if process.isRunning { process.terminate() }
        }
    }
}
