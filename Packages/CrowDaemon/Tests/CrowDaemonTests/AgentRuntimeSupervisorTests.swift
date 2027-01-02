#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing

@testable import CrowDaemon

/// The SDK runtime supervisor (crow#1618): crowd's half of the detached
/// runner. A fake world stands in for the OS — pids, process start times,
/// signals, and runners listening by socket path — so nothing is spawned and
/// no model is called (ADR 0012). Records, journals and bundle copies are
/// real files in a temp dir, never the live `rt`. The runner itself is tested
/// with `node --test` in `Packages/CrowDaemon/agent-runtime/`.
@Suite("Agent runtime supervisor")
struct AgentRuntimeSupervisorTests {

    // MARK: - Fake world

    /// crowd's end of a fake socket. The runner end gets frames on its queue.
    final class FakeConnection: AgentRunnerConnection, @unchecked Sendable {
        let frames: AsyncStream<[String: JSONValue]>
        private let continuation: AsyncStream<[String: JSONValue]>.Continuation
        private let lock = NSLock()
        private var closed = false
        weak var runner: FakeRunner?

        init(runner: FakeRunner) {
            self.runner = runner
            (frames, continuation) = AsyncStream.makeStream(of: [String: JSONValue].self)
        }

        var isClosed: Bool { lock.withLock { closed } }

        func send(_ frame: [String: JSONValue]) throws {
            guard !isClosed else { throw AgentRunnerHostError.send("closed") }
            runner?.receive(frame, from: self)
        }

        func close() {
            guard markClosed() else { return }
            continuation.finish()
            runner?.detach(self)
        }

        /// The runner sends.
        func deliver(_ frame: [String: JSONValue]) {
            guard !isClosed else { return }
            continuation.yield(frame)
        }

        /// The runner hangs up.
        func hangUp() {
            guard markClosed() else { return }
            continuation.finish()
        }

        private func markClosed() -> Bool {
            lock.withLock {
                if closed { return false }
                closed = true
                return true
            }
        }
    }

    /// A runner that speaks the socket protocol from memory.
    final class FakeRunner: @unchecked Sendable {
        let session: UUID
        let runnerID: String
        let pid: Int32
        let socketPath: String
        let recordPath: String
        weak var world: FakeWorld?
        private let queue = DispatchQueue(label: "fake-runner")
        private let lock = NSLock()

        // Behaviour, set before it runs.
        var protocolVersion = 1
        var answersHello = true
        var ignoresSigterm = false
        var dropAcks = false
        var started = false
        var turnRunning = false
        /// The welcome's `live_tasks` (crow#1696).
        var liveTasks: [String] = []
        /// The welcome's `harnesses` (crow#1868); nil leaves it out, as a
        /// runner older than that does.
        var harnesses: [String]?
        /// The welcome's `refuses_hosted_model`; false leaves it out, as an
        /// older runner does.
        var refusesHostedModel = true
        /// The welcome's `sdk_session_id`: the conversation it runs.
        var sdkSessionID: String?
        /// Exit with this status right after answering `start`.
        var crashAfterStart: Int32?
        var failing: [String: String] = [:]
        /// Extra fields a command's result carries, by command (crow#1631).
        var answers: [String: [String: JSONValue]] = [:]
        /// Commands a wedged runner takes in and never answers or acts on.
        var silent: Set<String> = []
        /// Seconds the process outlives its socket when it exits.
        var lingerAfterClose: Double?
        /// Seconds before each frame from crowd is handled: a busy runner.
        var receiveDelay: Double = 0
        var onExit: (@Sendable (Int32) -> Void)?

        // What happened.
        private(set) var received: [[String: JSONValue]] = []
        private(set) var journal: [(seq: Int, id: String, event: JSONValue)] = []
        private(set) var lastSeq = 0
        private(set) var acked = 0
        private(set) var connections = 0
        private(set) var exited = false
        private var connection: FakeConnection?
        private var closing = false
        private var exitWhenIdle = false

        init(session: UUID, runnerID: String, pid: Int32, socketPath: String, recordPath: String, world: FakeWorld) {
            self.session = session
            self.runnerID = runnerID
            self.pid = pid
            self.socketPath = socketPath
            self.recordPath = recordPath
            self.world = world
        }

        func snapshot<T>(_ read: (FakeRunner) -> T) -> T { lock.withLock { read(self) } }
        var frames: [[String: JSONValue]] { snapshot { $0.received } }
        func frames(_ type: String) -> [[String: JSONValue]] { frames.filter { $0["type"]?.stringValue == type } }
        var isConnected: Bool { snapshot { $0.connection != nil } }

        func receive(_ frame: [String: JSONValue], from conn: FakeConnection) {
            if receiveDelay > 0 {
                queue.asyncAfter(deadline: .now() + receiveDelay) { self.process(frame, conn) }
            } else {
                queue.async { self.process(frame, conn) }
            }
        }

        func detach(_ conn: FakeConnection) {
            queue.async { self.lock.withLock { if self.connection === conn { self.connection = nil } } }
        }

        private func process(_ frame: [String: JSONValue], _ conn: FakeConnection) {
            lock.lock()
            guard !exited else { lock.unlock(); return }
            received.append(frame)
            let type = frame["type"]?.stringValue ?? ""
            if type == "hello" {
                guard answersHello else { lock.unlock(); return }
                let old = connection
                connection = conn
                connections += 1
                ackLocked(frame["ack_through"]?.intValue ?? 0)
                var welcome: [String: JSONValue] = [
                    "type": .string("welcome"), "runner_id": .string(runnerID), "session_id": .string(session.uuidString),
                    "protocol": .int(protocolVersion), "pid": .int(Int(pid)),
                    "versions": .object(["events": .int(1), "node": .string("v22.0.0"), "sdk": .string("0.3.332")]),
                    "turn_state": .string(turnRunning ? "running" : (started ? "idle" : "not_started")),
                    "pending_requests": .array([]), "live_tasks": .array(liveTasks.map { .string($0) }),
                    "last_seq": .int(lastSeq), "started": .bool(started),
                    "closing": .bool(closing || exitWhenIdle),
                ]
                if let harnesses { welcome["harnesses"] = .array(harnesses.map { .string($0) }) }
                if refusesHostedModel { welcome["refuses_hosted_model"] = .bool(true) }
                if let sdkSessionID { welcome["sdk_session_id"] = .string(sdkSessionID) }
                let resend = journal.filter { $0.seq > acked }
                lock.unlock()
                if let old, old !== conn { old.hangUp() }
                conn.deliver(welcome)
                for entry in resend { conn.deliver(eventFrame(entry)) }
                return
            }
            guard conn === connection else { lock.unlock(); return }
            if type == "ack" {
                if !dropAcks { ackLocked(frame["through"]?.intValue ?? 0) }
                let done = closing && acked >= lastSeq
                lock.unlock()
                if done { finish(0, clean: true) }
                return
            }
            if silent.contains(type) { lock.unlock(); return }
            let id = frame["command_id"]?.stringValue
            if type == "start" { started = true }
            let failure = failing[type]
            var answer = answers[type] ?? [:]
            // As the real runner, unless a test scripted its answer: a
            // Claude Code `start` reports the settings sources it applied
            // (crow#1635), and a Codex or OpenCode review's reports that it
            // keeps the clone's config out (crow#1875, crow#2039).
            if type == "start", answers["start"] == nil {
                let options = frame["options"]?.objectValue
                if ["codex", "opencode"].contains(options?["harness"]?.stringValue ?? "") {
                    if options?["review_isolation"] == .bool(true) { answer["review_isolation"] = .bool(true) }
                } else {
                    answer["setting_sources"] = options?["setting_sources"]
                        ?? .array([.string("user"), .string("project"), .string("local")])
                }
            }
            lock.unlock()
            if let id {
                var result: [String: JSONValue] = ["type": .string("result"), "command_id": .string(id), "ok": .bool(failure == nil)]
                if let failure { result["error"] = .string(failure) } else { result.merge(answer) { _, new in new } }
                conn.deliver(result)
            }
            if type == "start", let status = crashAfterStart {
                queue.asyncAfter(deadline: .now() + 0.02) { self.finish(status, clean: false) }
            }
            if type == "shutdown", failure == nil {
                if frame["when"]?.stringValue == "idle", snapshot({ $0.turnRunning }) {
                    lock.withLock { exitWhenIdle = true }
                } else {
                    shutdownNow()
                }
            }
        }

        private func ackLocked(_ through: Int) {
            guard through <= lastSeq else { return }
            acked = max(acked, through)
            journal.removeAll { $0.seq <= acked }
        }

        private func eventFrame(_ entry: (seq: Int, id: String, event: JSONValue)) -> [String: JSONValue] {
            ["type": .string("event"), "runner_seq": .int(entry.seq), "event_id": .string(entry.id), "event": entry.event]
        }

        /// Send a frame now: a late answer to a command in ``silent``.
        func push(_ frame: [String: JSONValue]) {
            queue.async { self.lock.withLock { self.connection }?.deliver(frame) }
        }

        /// Publish one event: journal it, then send it if crowd is connected.
        func emit(_ event: JSONValue) {
            queue.async {
                self.lock.lock()
                self.lastSeq += 1
                let entry = (seq: self.lastSeq, id: "\(self.runnerID):\(self.lastSeq)", event: event)
                self.journal.append(entry)
                let conn = self.connection
                self.lock.unlock()
                conn?.deliver(self.eventFrame(entry))
            }
        }

        func drop() {
            queue.async {
                let conn = self.lock.withLock { () -> FakeConnection? in
                    defer { self.connection = nil }
                    return self.connection
                }
                conn?.hangUp()
            }
        }

        func turnEnded() {
            queue.async {
                let stop = self.lock.withLock { () -> Bool in
                    self.turnRunning = false
                    return self.exitWhenIdle
                }
                if stop { self.shutdownNow() }
            }
        }

        func shutdownNow() {
            let (alreadyClosing, connected) = lock.withLock { () -> (Bool, Bool) in
                defer { closing = true }
                return (closing, connection != nil)
            }
            if alreadyClosing { return }
            emit(.object(["v": .int(1), "type": .string("session.ended"), "payload": .object(["reason": .string("stopped")])]))
            if !connected { queue.async { self.finish(0, clean: true) } }
        }

        func signal(_ sig: Int32) {
            queue.async {
                if sig == SIGKILL {
                    self.finish(SIGKILL, clean: false)
                } else if sig == SIGTERM, !self.ignoresSigterm {
                    self.shutdownNow()
                }
            }
        }

        /// Exit. A clean exit removes its record and journal, as the real one
        /// does once everything is acked; a crash leaves them.
        func finish(_ status: Int32, clean: Bool) {
            let (already, conn) = lock.withLock { () -> (Bool, FakeConnection?) in
                defer {
                    exited = true
                    connection = nil
                }
                return (exited, connection)
            }
            if already { return }
            if clean { unlink(recordPath) }
            if let linger = lingerAfterClose {
                conn?.hangUp()
                queue.asyncAfter(deadline: .now() + linger) {
                    self.world?.exited(self)
                    self.onExit?(status)
                }
                return
            }
            world?.exited(self)
            conn?.hangUp()
            onExit?(status)
        }

        /// Start shutting down with no crowd connected: the last event waits
        /// in the journal, and the runner exits once crowd acks it.
        func beginClosing() {
            lock.withLock { closing = true }
            emit(.object(["v": .int(1), "type": .string("session.ended"), "payload": .object(["reason": .string("stopped")])]))
        }

        func crash(status: Int32 = 1 << 8) {
            queue.async { self.finish(status, clean: false) }
        }
    }

    final class FakeWorld: @unchecked Sendable {
        private let lock = NSLock()
        private var nextPid: Int32 = 70_000
        private var alive: [Int32: UInt64] = [:]
        private var listening: [String: FakeRunner] = [:]
        private(set) var runners: [FakeRunner] = []
        private(set) var launches: [AgentRunnerLaunch] = []
        private(set) var signals: [(pid: Int32, signal: Int32)] = []
        private(set) var connectAttempts: [String: Int] = [:]
        /// Each runner's `claude` (runner pid → its pid), and the ones that
        /// ignore SIGTERM.
        private var claudes: [Int32: Int32] = [:]
        private var stubbornClaudes: Set<Int32> = []
        /// Applied to each runner as it is launched.
        var configure: (@Sendable (FakeRunner) -> Void)?

        func read<T>(_ body: (FakeWorld) -> T) -> T { lock.withLock { body(self) } }

        func launch(_ launch: AgentRunnerLaunch, onExit: @escaping @Sendable (Int32) -> Void) throws -> Int32 {
            func arg(_ flag: String) -> String? {
                launch.arguments.firstIndex(of: flag).map { launch.arguments[$0 + 1] }
            }
            guard let sessionArg = arg("--session"), let session = UUID(uuidString: sessionArg),
                  let socket = arg("--socket"), let recordPath = arg("--record"),
                  let data = FileManager.default.contents(atPath: recordPath),
                  let record = try? AgentRunnerRecord.decode(data) else {
                throw AgentRunnerHostError.spawn("bad launch")
            }
            let pid = lock.withLock { () -> Int32 in
                nextPid += 1
                alive[nextPid] = UInt64(nextPid) * 1_000
                launches.append(launch)
                return nextPid
            }
            let runner = FakeRunner(
                session: session, runnerID: record.runnerID, pid: pid, socketPath: socket, recordPath: recordPath, world: self)
            runner.onExit = onExit
            configure?(runner)
            lock.withLock {
                listening[socket] = runner
                runners.append(runner)
            }
            return pid
        }

        /// A runner a previous crowd started: alive, listening, not our child.
        @discardableResult
        func adopt(_ record: AgentRunnerRecord, socket: String, recordPath: String, startTime: UInt64? = nil) -> FakeRunner {
            let pid = record.pid ?? 0
            let runner = FakeRunner(
                session: record.sessionID, runnerID: record.runnerID, pid: pid, socketPath: socket,
                recordPath: recordPath, world: self)
            runner.started = true
            lock.withLock {
                alive[pid] = startTime ?? record.processStartTime ?? 1
                listening[socket] = runner
                runners.append(runner)
            }
            return runner
        }

        func setAlive(_ pid: Int32, startTime: UInt64) { lock.withLock { alive[pid] = startTime } }

        /// Give a runner a `claude` in its own group.
        @discardableResult
        func addClaude(to runner: FakeRunner, ignoresSigterm: Bool = false) -> Int32 {
            lock.withLock {
                nextPid += 1
                alive[nextPid] = UInt64(nextPid) * 1_000
                claudes[runner.pid] = nextPid
                if ignoresSigterm { stubbornClaudes.insert(nextPid) }
                return nextPid
            }
        }

        func childGroupLeaders(of pid: Int32) -> [Int32] {
            lock.withLock { claudes[pid].flatMap { alive[$0] != nil ? [$0] : nil } ?? [] }
        }

        /// A signal to a `claude`'s group: SIGKILL ends it; SIGTERM does
        /// unless it ignores SIGTERM. True when `pid` is a `claude`.
        private func signalClaude(_ pid: Int32, _ sig: Int32) -> Bool {
            lock.withLock {
                guard claudes.values.contains(pid) else { return false }
                if sig == SIGKILL || (sig == SIGTERM && !stubbornClaudes.contains(pid)) { alive[pid] = nil }
                return true
            }
        }

        func connect(_ path: String) throws -> any AgentRunnerConnection {
            let runner = lock.withLock { () -> FakeRunner? in
                connectAttempts[path, default: 0] += 1
                return listening[path]
            }
            guard let runner, !runner.snapshot({ $0.exited }) else { throw AgentRunnerHostError.connect("refused") }
            return FakeConnection(runner: runner)
        }

        func isAlive(_ pid: Int32) -> Bool { lock.withLock { alive[pid] != nil } }
        func startTime(_ pid: Int32) -> UInt64? { lock.withLock { alive[pid] } }

        func signal(_ pid: Int32, _ sig: Int32) {
            let runner = lock.withLock { () -> FakeRunner? in
                signals.append((pid, sig))
                return runners.last { $0.pid == pid }
            }
            if signalClaude(pid, sig) { return }
            runner?.signal(sig)
        }

        func exited(_ runner: FakeRunner) {
            let claude = lock.withLock { () -> Int32? in
                alive[runner.pid] = nil
                if listening[runner.socketPath] === runner { listening[runner.socketPath] = nil }
                return claudes[runner.pid]
            }
            // The watcher: SIGTERM to `claude`'s group at once, SIGKILL later
            // (5 s for real; 1 s here, still past the tests' kill grace).
            if let claude {
                _ = signalClaude(claude, SIGTERM)
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { _ = self.signalClaude(claude, SIGKILL) }
            }
        }
    }

    struct FakeHost: AgentRunnerHost {
        let world: FakeWorld
        func launch(_ launch: AgentRunnerLaunch, onExit: @escaping @Sendable (Int32) -> Void) throws -> Int32 {
            try world.launch(launch, onExit: onExit)
        }
        func connect(_ socketPath: String) throws -> any AgentRunnerConnection { try world.connect(socketPath) }
        func isAlive(_ pid: Int32) -> Bool { world.isAlive(pid) }
        func startTime(_ pid: Int32) -> UInt64? { world.startTime(pid) }
        func signalGroup(_ pid: Int32, _ signal: Int32) { world.signal(pid, signal) }
        func childGroupLeaders(of pid: Int32) -> [Int32] { world.childGroupLeaders(of: pid) }
    }

    /// crowd's sessions, as the supervisor sees them.
    final class FakeSessions: @unchecked Sendable {
        private let lock = NSLock()
        var sessions: [UUID: Session] = [:]
        var flag = true
        var coderAuto = false
        var reviewAuto = true
        /// `managerAutoPermissionMode`, on by default as in the config.
        var managerAuto = true
        /// The kinds OpenCode runs without asking for (crow#2039).
        var withoutAsking: Set<SessionKind> = []
        /// `AppConfig.sdkRuntime.promptSuggestions` (#1734).
        var promptSuggestions = true
        /// What crowd adds to a session's `start` options (a review's
        /// settings sources and settings, crow#1635).
        var startOptions: [UUID: [String: JSONValue]] = [:]
        /// Each session's extra folders: an extra Manager's development root
        /// (crow#1750; Codex's writable roots, crow#1875).
        var extraDirectories: [UUID: [String]] = [:]
        var terminalLive: Set<UUID> = []
        /// Sessions whose panes tmux couldn't read.
        var terminalUnreadable: Set<UUID> = []
        var worktree: String
        /// The runner's environment; a stub unless a live test sets it.
        var env: [String: String] = ["PATH": "/usr/bin:/bin", "CROW_FAKE": "1"]
        private(set) var conversations: [UUID: [String]] = [:]
        private(set) var modes: [UUID: String] = [:]
        private(set) var fallbacks: [UUID] = []
        private(set) var statusChanges: [UUID] = []
        /// `turnCompleted` calls, with each turn's status (crow#1631).
        private(set) var turnsCompleted: [(UUID, String)] = []
        /// Runs as each `turnCompleted` arrives.
        var onTurnCompleted: (@Sendable (UUID, String) -> Void)?
        /// Runs as the fallback reaches crowd's terminal half (crow#1624).
        var onFallback: (@Sendable (UUID) -> Void)?
        /// Set, the fallback leaves the session on the SDK and says why: a
        /// review whose clone can't be made safe (crow#1635).
        var fallbackStays: String?
        private(set) var notifications: [(UUID, String)] = []
        private(set) var prepared: [UUID] = []
        /// Sessions auto-respond has a prompt in flight or held for (crow#1818).
        var autoRespondBusy: Set<UUID> = []
        /// Browsers following each session's SDK view (crow#1818).
        var viewers: [UUID: Int] = [:]
        /// Every park recorded (a date) or cleared (nil), in order.
        private(set) var parks: [(UUID, Date?)] = []
        /// Each session's stored scheduling calls (crow#1818).
        var scheduleCalls: [UUID: [AgentArmedSchedules.Call]] = [:]

        init(worktree: String) { self.worktree = worktree }

        func read<T>(_ body: (FakeSessions) -> T) -> T { lock.withLock { body(self) } }
        func update(_ body: (FakeSessions) -> Void) { lock.withLock { body(self) } }

        @discardableResult
        func add(kind: SessionKind = .work, agent: AgentKind = .claudeCode, runtime: AgentRuntime = .sdk,
                 status: SessionStatus = .active, conversation: String? = nil, mode: String? = nil,
                 model: String? = nil, effort: String? = nil) -> Session {
            var session = Session(name: "s-\(sessions.count)", kind: kind, agentKind: agent, agentRuntime: runtime)
            session.status = status
            session.harnessConversationID = conversation
            session.agentPermissionMode = mode
            // Chosen for the session's own agent, as crowd records it (crow#1872).
            if model != nil || effort != nil { session.chooseAgentOptions(model: model, effort: effort) }
            update { $0.sessions[session.id] = session }
            return session
        }

        var port: AgentRuntimeSupervisor.Sessions {
            AgentRuntimeSupervisor.Sessions(
                session: { id in self.read { $0.sessions[id] } },
                all: { self.read { Array($0.sessions.values) } },
                flagEnabled: { self.read { $0.flag } },
                coderViewAutoPermissionMode: { self.read { $0.coderAuto } },
                reviewAutoPermissionMode: { self.read { $0.reviewAuto } },
                managerAutoPermissionMode: { self.read { $0.managerAuto } },
                promptSuggestions: { self.read { $0.promptSuggestions } },
                runsWithoutAsking: { session in
                    let settings = self.read {
                        SDKRuntimeSettings(
                            openCodeJobsWithoutAsking: $0.withoutAsking.contains(.job),
                            openCodeManagersWithoutAsking: $0.withoutAsking.contains(.manager))
                    }
                    return settings.runsWithoutAsking(agent: session.agentKind, kind: session.kind)
                },
                terminalAgent: { id in
                    self.read { $0.terminalLive.contains(id) ? .live : $0.terminalUnreadable.contains(id) ? .unknown : .none }
                },
                prepareLaunch: { id in
                    self.update { $0.prepared.append(id) }
                    return self.read { $0.worktree }
                },
                additionalDirectories: { id in self.read { $0.extraDirectories[id] ?? [] } },
                environment: { _ in self.read { $0.env } },
                startOptions: { id in self.read { $0.startOptions[id] ?? [:] } },
                recordConversationID: { id, conversation, harness in
                    self.update {
                        // As crowd's: never for a session that runs another agent now.
                        if let session = $0.sessions[id], session.sdkHarness != harness { return }
                        $0.conversations[id, default: []].append(conversation)
                        $0.sessions[id]?.harnessConversationID = conversation
                    }
                },
                setPermissionMode: { id, mode in
                    self.update {
                        $0.modes[id] = mode
                        $0.sessions[id]?.agentPermissionMode = mode
                    }
                },
                setModelAndEffort: { id, model, effort in
                    self.update {
                        // As crowd's: empty is back to the default.
                        if model != nil || effort != nil {
                            $0.sessions[id]?.chooseAgentOptions(model: model, effort: effort)
                        }
                    }
                },
                turnCompleted: { id, status in
                    self.read { $0.onTurnCompleted }?(id, status)
                    self.update { $0.turnsCompleted.append((id, status)) }
                },
                fallBackToTerminal: { id in
                    self.read { $0.onFallback }?(id)
                    if let stayed = self.read({ $0.fallbackStays }) {
                        self.update { $0.fallbacks.append(id) }
                        return stayed
                    }
                    self.update {
                        $0.fallbacks.append(id)
                        $0.sessions[id]?.agentRuntime = .terminal
                    }
                    return nil
                },
                notifyFallback: { id, body in self.update { $0.notifications.append((id, body)) } },
                statusChanged: { id in self.update { $0.statusChanges.append(id) } },
                autoRespondKeepsRunner: { id in self.read { $0.autoRespondBusy.contains(id) } },
                viewers: { id in self.read { $0.viewers[id] ?? 0 } },
                setParked: { id, at in
                    self.update {
                        $0.parks.append((id, at))
                        $0.sessions[id]?.agentParkedAt = at
                    }
                },
                setCrashStopped: { id, at in self.update { $0.sessions[id]?.agentCrashStoppedAt = at } },
                scheduleCalls: { id in self.read { $0.scheduleCalls[id] ?? [] } })
        }
    }

    /// A sink that commits on every hand-over, like a batcher that never
    /// holds. A commit fails on demand, and then keeps its events and commits
    /// them again, ahead of anything newer, as `AgentEventBatcher` does; or it
    /// waits until released.
    actor TestSink: AgentRuntimeEventSink {
        struct WriteFailed: Error {}
        let inner = InMemoryAgentRuntimeEventSink()
        private nonisolated let handler = AgentRuntimeCommitHandlerBox()
        /// Handed over, not yet committed.
        private var held: [AgentRuntimeStoredEvent] = []
        private var committing: Set<String> = []
        private var failures: [String: Int] = [:]
        private var failEverything = false
        private var lastFailed = false
        private var holds: Set<String> = []
        private var releases: [String: CheckedContinuation<Void, Never>] = [:]
        /// Every event of every commit tried, in order.
        private(set) var attempts: [String] = []

        func fail(_ eventID: String, times: Int = 1) { failures[eventID] = times }
        func failAll(_ on: Bool) { failEverything = on }
        func hold(_ eventID: String) { holds.insert(eventID) }
        func isHolding(_ eventID: String) -> Bool { releases[eventID] != nil }
        func release(_ eventID: String) {
            holds.remove(eventID)
            releases.removeValue(forKey: eventID)?.resume()
        }

        func submit(_ event: AgentRuntimeStoredEvent) async {
            held.append(event)
            await commit(event.sessionID)
        }

        func flush(session: UUID) async throws {
            await commit(session)
            if lastFailed { throw WriteFailed() }
        }

        private func commit(_ session: UUID) async {
            let batch = held.filter { $0.sessionID == session && !committing.contains($0.eventID) }
            guard !batch.isEmpty else { return }
            attempts.append(contentsOf: batch.map(\.eventID))
            var failed = failEverything
            for event in batch {
                if let left = failures[event.eventID], left > 0 {
                    failures[event.eventID] = left - 1
                    failed = true
                }
            }
            if failed {
                lastFailed = true
                await handler.report(AgentRuntimeCommit(sessionID: session, ackThrough: [:], error: "write failed"))
                return
            }
            let ids = Set(batch.map(\.eventID))
            committing.formUnion(ids)
            for event in batch where holds.contains(event.eventID) {
                await withCheckedContinuation { releases[event.eventID] = $0 }
            }
            for event in batch {
                // Like the store: a runner event at or below its runner's
                // newest stored one is a resend.
                let last = await inner.lastStoredSeq(session: session, runnerID: event.runnerID)
                if event.runnerID != AgentRuntimeStoredEvent.crowdRunnerID, event.runnerSeq <= last { continue }
                await inner.submit(event)
            }
            held.removeAll { ids.contains($0.eventID) }
            committing.subtract(ids)
            lastFailed = false
            await handler.report(AgentRuntimeCommit(
                sessionID: session, ackThrough: AgentRuntimeCommit.ackThrough(batch.map(\.eventID)), error: nil))
        }

        func lastStoredEventID(session: UUID, runnerID: String) async -> String? {
            await inner.lastStoredEventID(session: session, runnerID: runnerID)
        }

        func hasItems(session: UUID) async -> Bool { await inner.hasItems(session: session) }

        nonisolated func setCommitHandler(_ handler: @escaping @Sendable (AgentRuntimeCommit) async -> Void) {
            self.handler.set(handler)
        }

        func events(session: UUID) async -> [AgentRuntimeStoredEvent] { await inner.events(session: session) }
    }

    // MARK: - Fixture

    struct Fixture {
        let root: URL
        let directory: AgentRunnerDirectory
        let world = FakeWorld()
        let sessions: FakeSessions
        let sink = InMemoryAgentRuntimeEventSink()
        let tools: AgentRuntimeSupervisor.Tools

        init(rtPath: String? = nil) throws {
            // Short: a runner socket path must fit in sun_path.
            let base = NSTemporaryDirectory().count > 50 ? "/tmp" : NSTemporaryDirectory()
            let root = URL(fileURLWithPath: base).appendingPathComponent("c\(UUID().uuidString.prefix(4))")
            self.root = root
            let rt = root.appendingPathComponent(rtPath ?? "r")
            directory = AgentRunnerDirectory(root: rt)
            let bundleDir = root.appendingPathComponent("bundle")
            try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
            try Data("// fake runner\n".utf8).write(to: bundleDir.appendingPathComponent("agent-runner.mjs"))
            try Data(#"{"protocol":1,"runner_protocol":1,"sdk_version":"0.3.332","claude_code_version":"2.1.332","node_min":"18.14.0"}"#.utf8)
                .write(to: bundleDir.appendingPathComponent("versions.json"))
            let versions = AgentRuntimeVersions(
                protocolVersion: 1, sdkVersion: "0.3.332", claudeCodeVersion: "2.1.332", nodeMin: "18.14.0", runnerProtocol: 1)
            tools = AgentRuntimeSupervisor.Tools(
                nodePath: "/fake/node", binaryPath: "/fake/claude",
                bundle: AgentRuntimeBundle(directory: bundleDir, versions: versions),
                nodeVersion: "v22.0.0", binaryVersion: "2.1.332")
            let worktree = root.appendingPathComponent("worktree")
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
            sessions = FakeSessions(worktree: worktree.path)
        }

        /// The default: windows wide enough that a busy test host (the whole
        /// package's suites share one cooperative thread pool) never turns a
        /// clean exit into a kill. A clean flow doesn't wait them out.
        static let timing = AgentRuntimeSupervisor.Timing(
            welcome: .seconds(5), startConnect: .seconds(5), killGrace: .milliseconds(150),
            stopWait: .seconds(5), startWait: .seconds(5), command: .seconds(5),
            backoffMin: .milliseconds(10), backoffMax: .milliseconds(40), poll: .milliseconds(10),
            crashWindow: 600, crashLimit: 3, reaperInterval: .seconds(3600))

        /// For the tests that wait a window out: a runner that never welcomes
        /// crowd, or never stops.
        static let fast = AgentRuntimeSupervisor.Timing(
            welcome: .milliseconds(300), startConnect: .seconds(2), killGrace: .milliseconds(150),
            stopWait: .milliseconds(400), startWait: .milliseconds(400), command: .seconds(2),
            backoffMin: .milliseconds(10), backoffMax: .milliseconds(40), poll: .milliseconds(10),
            crashWindow: 600, crashLimit: 3, reaperInterval: .seconds(3600))

        func supervisor(
            tools: Result<AgentRuntimeSupervisor.Tools, AgentRuntimeError>? = nil,
            sink: (any AgentRuntimeEventSink)? = nil,
            timing: AgentRuntimeSupervisor.Timing = Self.timing,
            now: @escaping @Sendable () -> Date = { Date() }
        ) -> AgentRuntimeSupervisor {
            let result = tools ?? .success(self.tools)
            return AgentRuntimeSupervisor(
                directory: directory, host: FakeHost(world: world), sink: sink ?? self.sink, sessions: sessions.port,
                tools: { _ in result }, timing: timing, crowdVersion: "test", log: { _ in }, now: now)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }

        func event(_ type: String, _ payload: [String: JSONValue] = [:]) -> JSONValue {
            .object(["v": .int(1), "at": .string("2026-12-08T00:00:00.000Z"), "type": .string(type), "payload": .object(payload)])
        }

        func stored(_ id: UUID) async -> [AgentRuntimeStoredEvent] { await sink.events(session: id) }

        func storedTypes(_ id: UUID) async -> [String] {
            await stored(id).compactMap { $0.event.objectValue?["type"]?.stringValue }
        }

        func record(_ id: UUID, pid: Int32?, startTime: UInt64?, runnerID: String = AgentRunnerRecord.newRunnerID()) throws -> AgentRunnerRecord {
            try directory.ensure()
            let record = AgentRunnerRecord(
                sessionID: id, runnerID: runnerID, pid: pid, processStartTime: startTime, protocolVersion: 1,
                bundleVersion: "0.3.332-aaaaaaaaaaaa", nodeVersion: "v22.0.0", sdkVersion: "0.3.332",
                claudeVersion: "2.1.332", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
            try directory.createRecord(record)
            return record
        }
    }

    static func eventually(_ timeout: Duration = .seconds(5), _ check: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await check() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await check()
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    // MARK: - Start

    @Test("start spawns a detached runner from a bundle copy and resumes by id, never continue")
    func startSpawnsAndResumesByID() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(conversation: "conv-1")
        let supervisor = f.supervisor()

        let info = try await supervisor.start(session: session.id)
        #expect(info.state == .running)
        #expect(info.connected)

        let launch = try #require(f.world.read { $0.launches.first })
        #expect(launch.executable == "/fake/node")
        let version = AgentRuntimeSupervisor.bundleVersion(f.tools.bundle)
        let copied = f.directory.bundles.appendingPathComponent(version).appendingPathComponent("agent-runner.mjs").path
        #expect(launch.arguments == [
            copied, "--session", session.id.uuidString, "--socket", f.directory.socketPath(session.id),
            "--record", f.directory.recordPath(session.id),
        ])
        #expect(exists(copied))
        #expect(launch.logPath == f.directory.logPath(session.id))
        #expect(launch.environment["CROW_FAKE"] == "1")

        let record = try #require(f.directory.readRecord(session.id))
        #expect(record.pid == info.pid)
        #expect(record.processStartTime == UInt64(try #require(info.pid)) * 1_000)
        #expect(record.runnerID == info.runnerID)
        #expect(record.bundleVersion == version)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: f.directory.root.path)[.posixPermissions] as? Int)
        #expect(mode == 0o700)

        let runner = try #require(f.world.read { $0.runners.first })
        let start = try #require(runner.frames("start").first)
        let options = try #require(start["options"]?.objectValue)
        #expect(options["resume"]?.stringValue == "conv-1")
        #expect(options["continue"] == nil)
        #expect(options["cwd"]?.stringValue == f.sessions.worktree)
        #expect(options["claude"]?.stringValue == "/fake/claude")
        // The harness is named (crow#1868), and the executable still goes as
        // `claude`, which a runner bundle older than crowd reads.
        #expect(options["harness"]?.stringValue == "claude")
        #expect(options["binary"] == nil)
        // D12: a work session starts in plan mode, and the mode is kept.
        #expect(options["permission_mode"]?.stringValue == "plan")
        #expect(f.sessions.read { $0.modes[session.id] } == "plan")
        #expect(f.sessions.read { $0.prepared } == [session.id])
        #expect(runner.frames("hello").first?["ack_through"]?.intValue == 0)
        #expect(supervisor.runnerInfo(session: session.id).state == .running)
    }

    /// crow#1635: a review's runner gets crowd's settings sources and settings
    /// in its `start` options, and the review permission posture (D12): `auto`
    /// with `reviewAutoPermissionMode`, else `default`.
    @Test("a review starts with crowd's start options and the review permission posture")
    func reviewStartOptions() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let review = f.sessions.add(kind: .review)
        let manual = f.sessions.add(kind: .review)
        let reviewOptions: [String: JSONValue] = [
            "setting_sources": .array([.string("user")]),
            "settings": .object(["permissions": .object(["allow": .array([.string("Bash(crow *)")])])]),
            // crowd's own keys win over anything a port would add.
            "cwd": .string("/elsewhere"),
        ]
        f.sessions.update {
            $0.startOptions[review.id] = reviewOptions
            $0.startOptions[manual.id] = reviewOptions
        }
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: review.id)
        f.sessions.update { $0.reviewAuto = false }
        _ = try await supervisor.start(session: manual.id)

        let starts = f.world.read { $0.runners }.compactMap { $0.frames("start").first?["options"]?.objectValue }
        #expect(starts.count == 2)
        for options in starts {
            #expect(options["setting_sources"] == .array([.string("user")]))
            #expect(options["settings"] == reviewOptions["settings"])
            #expect(options["cwd"]?.stringValue == f.sessions.worktree)
        }
        #expect(starts.map { $0["permission_mode"]?.stringValue } == ["auto", "default"])
        #expect(f.sessions.read { $0.modes[review.id] } == "auto")
    }

    /// #1734: every `start` carries `prompt_suggestions`, read from the
    /// setting at that start: true by default, false once it is turned off,
    /// and a port's own option never overrides it.
    @Test("start sends prompt_suggestions from the setting, read per start")
    func startSendsPromptSuggestions() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let on = f.sessions.add()
        let off = f.sessions.add()
        f.sessions.update { $0.startOptions[off.id] = ["prompt_suggestions": .bool(true)] }
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: on.id)
        f.sessions.update { $0.promptSuggestions = false }
        _ = try await supervisor.start(session: off.id)

        let starts = f.world.read { $0.runners }.compactMap { $0.frames("start").first?["options"]?.objectValue }
        #expect(starts.map { $0["prompt_suggestions"] } == [.bool(true), .bool(false)])
    }

    /// A runner that doesn't report the review's settings sources back is an
    /// older bundle that would ignore them: the start is refused and the
    /// runner stopped, so the review never runs with the clone's config.
    @Test("a review is refused on a runner that doesn't apply its settings sources")
    func reviewRefusedOnAnOlderRunner() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let review = f.sessions.add(kind: .review)
        f.sessions.update { $0.startOptions[review.id] = ["setting_sources": .array([.string("user")])] }
        // An older runner: its `start` answer carries no sources.
        f.world.configure = { $0.answers["start"] = [:] }
        let supervisor = f.supervisor()
        do {
            _ = try await supervisor.start(session: review.id)
            Issue.record("the review started on an older runner")
        } catch AgentRuntimeError.refused(let why) {
            #expect(why.contains("older than crowd"))
        }
        #expect(supervisor.runnerInfo(session: review.id).state == .stopped)

        // A work session sends no sources, so any runner will do.
        let work = f.sessions.add()
        _ = try await supervisor.start(session: work.id)
        #expect(supervisor.runnerInfo(session: work.id).state == .running)
    }

    /// Defense in depth (#1635): a review whose start options carry no
    /// `["user"]` settings sources, whatever the reason, never gets a `start`.
    @Test("a review start without crowd's settings sources is refused before the start frame")
    func reviewRefusedWithoutSettingSources() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let none = f.sessions.add(kind: .review)
        let project = f.sessions.add(kind: .review)
        f.sessions.update { $0.startOptions[project.id] = ["setting_sources": .array([.string("user"), .string("project")])] }
        let supervisor = f.supervisor()
        for review in [none, project] {
            do {
                _ = try await supervisor.start(session: review.id)
                Issue.record("a review started without user-only settings sources")
            } catch AgentRuntimeError.refused(let why) {
                #expect(why.contains("won't start a runner that could load the pull request's own config"))
            }
            #expect(supervisor.runnerInfo(session: review.id).state == .stopped)
        }
        #expect(f.world.read { $0.runners }.allSatisfy { $0.frames("start").isEmpty })
    }

    @Test("auto permission mode when coderViewAutoPermissionMode is on; a stored mode wins")
    func permissionModePerKind() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.sessions.update { $0.coderAuto = true }
        let auto = f.sessions.add()
        let kept = f.sessions.add(mode: "acceptEdits")
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: auto.id)
        _ = try await supervisor.start(session: kept.id)
        let modes = f.world.read { $0.runners }.compactMap {
            $0.frames("start").first?["options"]?.objectValue?["permission_mode"]?.stringValue
        }
        #expect(modes == ["auto", "acceptEdits"])
    }

    @Test("a second start returns the running runner")
    func secondStartReturnsExisting() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        let first = try await supervisor.start(session: session.id)
        let second = try await supervisor.start(session: session.id)
        #expect(first.runnerID == second.runnerID)
        #expect(f.world.read { $0.launches.count } == 1)
    }

    @Test("start is refused unless the flag, the session, the host and the terminal allow it")
    func gatingRefusals() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let ok = f.sessions.add()
        let terminal = f.sessions.add(runtime: .terminal)
        let cursor = f.sessions.add(agent: .cursor)
        let archived = f.sessions.add(status: .archived)
        let busy = f.sessions.add()
        let unreadable = f.sessions.add()
        f.sessions.update {
            $0.terminalLive = [busy.id]
            $0.terminalUnreadable = [unreadable.id]
        }

        func refusal(_ id: UUID, _ supervisor: AgentRuntimeSupervisor) async -> String? {
            do {
                _ = try await supervisor.start(session: id)
                return nil
            } catch AgentRuntimeError.refused(let why) {
                return why
            } catch {
                return "unexpected \(error)"
            }
        }
        let supervisor = f.supervisor()
        #expect(await refusal(terminal.id, supervisor)?.contains("terminal runtime") == true)
        // An agent the runtime runs only (crow#1872).
        #expect(await refusal(cursor.id, supervisor)?.contains("Claude Code, Codex, OpenCode, Grok Build and Antigravity only") == true)
        // crow#1685: archived says so, and how to bring it back.
        #expect(await refusal(archived.id, supervisor)
            == AgentInputError.archivedMessage(name: archived.name, id: archived.id))
        #expect(await refusal(busy.id, supervisor)?.contains("one agent") == true)
        // Panes it can't read could hold an agent: no start until they can be read.
        #expect(await refusal(unreadable.id, supervisor)?.contains("couldn't read") == true)
        #expect(await refusal(UUID(), supervisor)?.contains("No session") == true)

        let notReady = f.supervisor(tools: .failure(.refused("The SDK runtime can't run on this host: no node.")))
        #expect(await refusal(ok.id, notReady)?.contains("no node") == true)

        f.sessions.update { $0.flag = false }
        #expect(await refusal(ok.id, supervisor)?.contains("SDK runtime is off") == true)
        #expect(f.world.read { $0.launches.isEmpty })
        #expect(f.sessions.read { $0.prepared.isEmpty })
    }

    @Test("turning the flag off stops no runner")
    func flagOffKeepsRunners() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        f.sessions.update { $0.flag = false }
        await supervisor.reap()
        try await Task.sleep(for: .milliseconds(50))
        #expect(supervisor.runnerInfo(session: session.id).state == .running)
        #expect(f.world.read { $0.runners[0].frames("shutdown").isEmpty })
    }

    // MARK: - Completed and archived sessions (crow#1685)

    @Test("a completed session's runner starts, resuming its conversation, and the session stays completed")
    func completedSessionStarts() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(status: .completed, conversation: "conv-done")
        let supervisor = f.supervisor()
        let info = try await supervisor.start(session: session.id)
        #expect(info.state == .running && info.connected)
        let runner = try #require(f.world.read { $0.runners.first })
        #expect(runner.frames("start").first?["options"]?.objectValue?["resume"]?.stringValue == "conv-done")
        #expect(f.sessions.read { $0.sessions[session.id]?.status } == .completed)
    }

    @Test("a completed session's runner is retired only once idle long enough, with no turn or request open")
    func completedRunnerRetiredWhenIdle() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let clock = Clock()
        let supervisor = f.supervisor(now: { clock.now })
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        func info() -> AgentRunnerInfo { supervisor.runnerInfo(session: session.id) }
        func reapAndSettle() async throws {
            await supervisor.reap()
            try await Task.sleep(for: .milliseconds(80))
        }
        let idle = AgentRuntimeSupervisor.Timing().completedIdle
        #expect(idle == 600, "ten minutes, as the operator decided")

        // Marked completed mid-turn (a merged PR, say): the turn goes on.
        runner.emit(f.event("turn.started"))
        #expect(await Self.eventually { info().turnState == "running" })
        f.sessions.update { $0.sessions[session.id]?.status = .completed }
        clock.advance(idle * 6)
        try await reapAndSettle()
        #expect(runner.frames("shutdown").isEmpty, "a running turn keeps it")

        // An open approval keeps it too.
        runner.emit(f.event("request.opened", ["request_id": .string("request:claude:a")]))
        runner.emit(f.event("turn.completed"))
        #expect(await Self.eventually { info().turnState == "idle" && info().pendingRequests == ["request:claude:a"] })
        clock.advance(idle * 6)
        try await reapAndSettle()
        #expect(runner.frames("shutdown").isEmpty, "an open request keeps it")

        // Answered: idle from then on, and kept until the window passes.
        runner.emit(f.event("request.resolved", ["request_id": .string("request:claude:a")]))
        #expect(await Self.eventually { info().pendingRequests.isEmpty })
        clock.advance(idle - 1)
        try await reapAndSettle()
        #expect(runner.frames("shutdown").isEmpty, "not idle long enough yet")
        #expect(info().state == .running)

        clock.advance(1)
        await supervisor.reap()
        #expect(await Self.eventually { runner.snapshot { $0.exited } })
        #expect(runner.frames("shutdown").first?["when"]?.stringValue == "now")
        #expect(await Self.eventually { info().state == .stopped })
        #expect(f.sessions.read { $0.fallbacks.isEmpty }, "an expected stop, not a crash")
    }

    @Test("a completed session's runner is kept while background work its turn left runs, and retired once it ends (crow#1696)")
    func completedRunnerKeptForBackgroundWork() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let clock = Clock()
        let supervisor = f.supervisor(now: { clock.now })
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        func info() -> AgentRunnerInfo { supervisor.runnerInfo(session: session.id) }
        func task(_ id: String, _ status: String, ambient: Bool = false) -> JSONValue {
            var payload: [String: JSONValue] = [
                "task_id": .string(id), "kind": .string("shell"), "status": .string(status),
                "description": .string("make"), "started_at": .string("2026-12-08T00:00:00.000Z"),
                "is_backgrounded": .bool(true),
            ]
            if ambient { payload["ambient"] = .bool(true) }
            return f.event("task.updated", payload)
        }
        func reapAndSettle() async throws {
            await supervisor.reap()
            try await Task.sleep(for: .milliseconds(80))
        }
        let idle = AgentRuntimeSupervisor.Timing().completedIdle

        // The turn ran a command in the background and ended; an ambient
        // watch runs too, and never counts.
        runner.emit(f.event("turn.started"))
        runner.emit(task("b1", "running"))
        runner.emit(task("w0", "running", ambient: true))
        runner.emit(f.event("turn.completed"))
        #expect(await Self.eventually { info().turnState == "idle" && info().liveTasks == ["b1"] })
        #expect(info().json.objectValue?["live_tasks"] == .array([.string("b1")]))
        f.sessions.update { $0.sessions[session.id]?.status = .completed }
        clock.advance(idle * 6)
        try await reapAndSettle()
        #expect(runner.frames("shutdown").isEmpty, "the command still runs")

        // A crowd that reconnects learns what runs from the welcome.
        runner.snapshot { $0.liveTasks = ["b1", "k1"] }
        runner.drop()
        #expect(await Self.eventually { runner.snapshot { $0.connections == 2 } && info().liveTasks == ["b1", "k1"] })
        runner.snapshot { $0.liveTasks = [] }

        // They end: idle from then on, and retired once the window passes.
        // The last end is a status change, so the flag-off reconciler, which
        // waits on background work, looks again.
        let changesBefore = f.sessions.read { $0.statusChanges.count }
        runner.emit(task("b1", "completed"))
        runner.emit(task("k1", "stopped"))
        #expect(await Self.eventually { info().liveTasks.isEmpty })
        #expect(await Self.eventually { f.sessions.read { $0.statusChanges.count } > changesBefore })
        clock.advance(idle - 1)
        try await reapAndSettle()
        #expect(runner.frames("shutdown").isEmpty, "not idle long enough yet")
        clock.advance(1)
        await supervisor.reap()
        #expect(await Self.eventually { runner.snapshot { $0.exited } })
        #expect(runner.frames("shutdown").first?["when"]?.stringValue == "now")
    }

    @Test("the runner's session.ended ends what it ran: no live task outlives it (crow#1696)")
    func sessionEndedClearsLiveTasks() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        runner.emit(f.event("task.updated", [
            "task_id": .string("k1"), "kind": .string("subagent"), "status": .string("running"),
            "description": .string("Survey"), "started_at": .string("2026-12-08T00:00:00.000Z"),
            "is_backgrounded": .bool(true),
        ]))
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).liveTasks == ["k1"] })
        runner.emit(f.event("session.ended", ["reason": .string("stopped")]))
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).liveTasks.isEmpty })
    }

    @Test("a message to a completed session's runner restarts its idle window")
    func messageKeepsCompletedRunner() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(status: .completed)
        let clock = Clock()
        let supervisor = f.supervisor(now: { clock.now })
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        let idle = AgentRuntimeSupervisor.Timing().completedIdle
        clock.advance(idle + 60)
        try await supervisor.send(session: session.id, content: [.text("one more thing")], commandID: UUID(), mode: .start)
        await supervisor.reap()
        try await Task.sleep(for: .milliseconds(80))
        #expect(runner.frames("shutdown").isEmpty)
        #expect(supervisor.runnerInfo(session: session.id).state == .running)
    }

    @Test("an archived session's runner is stopped at the next reap, idle or not")
    func archivedRunnerStoppedAtOnce() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        runner.emit(f.event("turn.started"))
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).turnState == "running" })
        f.sessions.update { $0.sessions[session.id]?.status = .archived }
        await supervisor.reap()
        #expect(await Self.eventually { runner.snapshot { $0.exited } })
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .stopped })
    }

    // MARK: - Parking idle runners (crow#1818)

    /// A started runner for a session, with a clock the test moves.
    struct ParkSetup {
        let f: Fixture
        let session: Session
        let supervisor: AgentRuntimeSupervisor
        let runner: FakeRunner
        let clock: Clock

        static let window = AgentRuntimeSupervisor.Timing().completedIdle

        func info() -> AgentRunnerInfo { supervisor.runnerInfo(session: session.id) }
        var parkedAt: Date? { f.sessions.read { $0.sessions[session.id]?.agentParkedAt } }
        var parked: Bool { !runner.frames("shutdown").isEmpty }

        /// Move the clock on, reap, and let what the reap started settle.
        func idle(for seconds: TimeInterval) async throws {
            clock.advance(seconds)
            await supervisor.reap()
            try await Task.sleep(for: .milliseconds(80))
        }

        /// The runner stopped as a park does: told to shut down now, gone,
        /// and the park recorded at the clock's time.
        func expectParked(sourceLocation: SourceLocation = #_sourceLocation) async {
            #expect(await AgentRuntimeSupervisorTests.eventually { info().state == .stopped },
                    sourceLocation: sourceLocation)
            #expect(runner.frames("shutdown").first?["when"]?.stringValue == "now", sourceLocation: sourceLocation)
            #expect(runner.snapshot { $0.exited }, sourceLocation: sourceLocation)
            #expect(parkedAt == clock.now, sourceLocation: sourceLocation)
        }
    }

    private func parkSetup(
        status: SessionStatus = .active, kind: SessionKind = .work,
        timing: AgentRuntimeSupervisor.Timing = Fixture.timing
    ) async throws -> ParkSetup {
        let f = try Fixture()
        let session = f.sessions.add(kind: kind, status: status, conversation: "conv-parked")
        let clock = Clock()
        let supervisor = f.supervisor(timing: timing, now: { clock.now })
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        return ParkSetup(f: f, session: session, supervisor: supervisor, runner: runner, clock: clock)
    }

    @Test("retirement: an open SDK session parks in any status, never the primary Manager; the rest keep their rule")
    func parkRetirementRule() {
        func session(_ status: SessionStatus, kind: SessionKind = .work, id: UUID = UUID(),
                     runtime: AgentRuntime = .sdk) -> Session {
            var s = Session(id: id, name: "s", kind: kind, agentKind: .claudeCode, agentRuntime: runtime)
            s.status = status
            return s
        }
        typealias S = AgentRuntimeSupervisor
        for status in [SessionStatus.active, .paused, .inReview] {
            #expect(S.retirement(session(status)) == .park)
        }
        #expect(S.retirement(session(.active, kind: .manager)) == .park, "an extra Manager parks")
        #expect(S.retirement(session(.active, kind: .review)) == .park)
        #expect(S.retirement(session(.active, kind: .manager, id: AppState.managerSessionID)) == nil,
                "the primary Manager is never parked")
        #expect(S.retirement(session(.completed)) == .whenIdle("the session is completed"),
                "a completed session keeps crow#1685's rule")
        #expect(S.retirement(session(.archived)) == .now("the session is archived"))
        #expect(S.retirement(session(.active, runtime: .terminal))
                == .now("the session is on the terminal runtime"))
        // A snooze changes when, not whether (crow#1828): the rule is the same.
        var snoozed = session(.active, id: AppState.managerSessionID)
        snoozed.snoozedUntil = SessionSnooze.indefiniteUntil
        #expect(S.retirement(snoozed) == nil, "nor when it is snoozed")
        #expect(S.retirement(nil) == .now("the session was deleted"))
    }

    @Test("a snoozed session's runner parks on the next reap, without the idle window (crow#1828)")
    func snoozedRunnerParksAtOnce() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        try await s.idle(for: 1)
        #expect(!s.parked, "not snoozed: kept for the idle window")
        s.f.sessions.update { $0.sessions[s.session.id]?.snoozedUntil = SessionSnooze.indefiniteUntil }
        try await s.idle(for: 1)
        await s.expectParked()
        #expect(s.f.sessions.read { $0.sessions[s.session.id]?.isAgentParked } == true)
    }

    @Test("the park guards still hold a snoozed session's runner (crow#1828)")
    func snoozedRunnerKeepsTheGuards() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        s.f.sessions.update { $0.sessions[s.session.id]?.snoozedUntil = SessionSnooze.indefiniteUntil }
        s.runner.emit(s.f.event("turn.started"))
        #expect(await Self.eventually { s.info().turnState == "running" })
        try await s.idle(for: ParkSetup.window * 6)
        #expect(!s.parked, "a running turn keeps it")
        s.runner.emit(s.f.event("turn.completed"))
        #expect(await Self.eventually { s.info().turnState == "idle" })
        s.f.sessions.update { $0.viewers[s.session.id] = 1 }
        try await s.idle(for: 1)
        #expect(!s.parked, "its SDK view open in a browser keeps it")
        s.f.sessions.update { $0.viewers[s.session.id] = 0 }
        try await s.idle(for: 1)
        await s.expectParked()
    }

    @Test("an active, paused, inReview or extra Manager session's runner is parked after 10 idle minutes, and its claude exits")
    func idleRunnerIsParked() async throws {
        for (status, kind) in [(SessionStatus.active, SessionKind.work), (.paused, .work), (.inReview, .work),
                               (.active, .manager)] {
            let s = try await parkSetup(status: status, kind: kind)
            defer { s.f.cleanUp() }
            let claude = s.f.world.addClaude(to: s.runner)
            #expect(ParkSetup.window == 600, "the existing completedIdle: no new setting")
            try await s.idle(for: ParkSetup.window - 1)
            #expect(!s.parked, "\(status) \(kind): not idle long enough yet")
            #expect(s.parkedAt == nil)

            try await s.idle(for: 1)
            await s.expectParked()
            #expect(!s.f.world.isAlive(s.runner.pid), "agent_runner.pid names no live process")
            #expect(await Self.eventually { !s.f.world.isAlive(claude) }, "its claude is gone too")
            #expect(s.f.sessions.read { $0.sessions[s.session.id]?.isAgentParked } == true)
        }
    }

    @Test("a completed session's idle runner is retired as crow#1685 says, and never recorded as parked")
    func completedRunnerIsNotParked() async throws {
        let done = try await parkSetup(status: .completed)
        defer { done.f.cleanUp() }
        try await done.idle(for: ParkSetup.window)
        #expect(await Self.eventually { done.info().state == .stopped })
        #expect(done.f.sessions.read { $0.parks.isEmpty })
    }

    @Test("the primary Manager's runner is never parked")
    func primaryManagerNeverParked() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.sessions.update {
            $0.sessions[AppState.managerSessionID] = Session(
                id: AppState.managerSessionID, name: "Manager", kind: .manager, agentKind: .claudeCode,
                agentRuntime: .sdk)
        }
        let clock = Clock()
        let supervisor = f.supervisor(now: { clock.now })
        _ = try await supervisor.start(session: AppState.managerSessionID)
        let runner = try #require(f.world.read { $0.runners.first })
        clock.advance(ParkSetup.window * 100)
        await supervisor.reap()
        try await Task.sleep(for: .milliseconds(80))
        #expect(runner.frames("shutdown").isEmpty)
        #expect(f.sessions.read { $0.parks.isEmpty })
    }

    @Test("park guard: a running turn keeps the runner")
    func parkGuardRunningTurn() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        s.runner.emit(s.f.event("turn.started"))
        #expect(await Self.eventually { s.info().turnState == "running" })
        try await s.idle(for: ParkSetup.window * 6)
        #expect(!s.parked)
        s.runner.emit(s.f.event("turn.completed"))
        #expect(await Self.eventually { s.info().turnState == "idle" })
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
    }

    @Test("park guard: an open approval or question keeps the runner")
    func parkGuardOpenRequest() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        s.runner.emit(s.f.event("request.opened", ["request_id": .string("request:claude:q")]))
        #expect(await Self.eventually { s.info().pendingRequests == ["request:claude:q"] })
        try await s.idle(for: ParkSetup.window * 6)
        #expect(!s.parked)
        s.runner.emit(s.f.event("request.resolved", ["request_id": .string("request:claude:q")]))
        #expect(await Self.eventually { s.info().pendingRequests.isEmpty })
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
    }

    @Test("park guard: a Stop in progress keeps the runner")
    func parkGuardStopInProgress() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        // A Force stop is tracked until its turn reports the end.
        try await s.supervisor.forceStop(session: s.session.id, commandID: "force-1")
        #expect(s.info().stop != nil)
        try await s.idle(for: ParkSetup.window * 6)
        #expect(!s.parked)
        s.runner.emit(s.f.event("turn.completed", ["status": .string("interrupted")]))
        #expect(await Self.eventually { s.info().stop == nil })
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
    }

    @Test("park guard: a live background shell, Monitor or subagent keeps the runner; an ambient one doesn't")
    func parkGuardLiveTask() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        func task(_ id: String, _ kind: String, _ status: String, ambient: Bool = false) -> JSONValue {
            var payload: [String: JSONValue] = [
                "task_id": .string(id), "kind": .string(kind), "status": .string(status),
                "description": .string("work"), "started_at": .string("2026-12-08T00:00:00.000Z"),
                "is_backgrounded": .bool(true),
            ]
            if ambient { payload["ambient"] = .bool(true) }
            return s.f.event("task.updated", payload)
        }
        // Claude Code's task ids, then the Codex runner's: a command or a
        // subagent past its turn is a task named by its row (crow#1870). Then
        // a daemon and a schedule Antigravity left running (crow#2044).
        let codexItem = "item:codex:019f3b2a-0000-7000-8000-0000000000aa"
        let antigravityItem = "item:antigravity:019f3b2a-0000-7000-8000-0000000000bb"
        for (id, kind) in [
            ("b1", "shell"), ("m1", "monitor"), ("k1", "subagent"),
            ("\(codexItem):call_dev", "shell"), ("\(codexItem):call_spawn#run2", "subagent"),
            ("\(antigravityItem):daemon", "shell"), ("\(antigravityItem):schedule", "monitor"),
        ] {
            s.runner.emit(task(id, kind, "running"))
            #expect(await Self.eventually { s.info().liveTasks == [id] })
            try await s.idle(for: ParkSetup.window * 6)
            #expect(!s.parked, "a live \(kind) keeps it")
            s.runner.emit(task(id, kind, "completed"))
            #expect(await Self.eventually { s.info().liveTasks.isEmpty })
        }
        // In a turn, so its end says the ambient task was read.
        s.runner.emit(s.f.event("turn.started"))
        #expect(await Self.eventually { s.info().turnState == "running" })
        s.runner.emit(task("w0", "monitor", "running", ambient: true))
        s.runner.emit(s.f.event("turn.completed"))
        #expect(await Self.eventually { s.info().turnState == "idle" })
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// A finished call to a scheduling tool, as the runner reports it.
    static func scheduleCall(
        _ f: Fixture, _ tool: String, at: Date, input: [String: JSONValue], output: String = "",
        error: Bool = false, id: String = "item:claude:\(UUID().uuidString)"
    ) -> JSONValue {
        f.event("item.upserted", [
            "item_id": .string(id), "turn_id": .string("turn:1"), "kind": .string("tool_call"),
            "status": .string("completed"), "tool_name": .string(tool), "input": .object(input),
            "output_text": .string(output), "is_error": .bool(error),
            "started_at": .string(timestamp(at)), "completed_at": .string(timestamp(at)),
        ])
    }

    @Test("park guard: a wakeup the agent scheduled keeps the runner until it is due, or cancelled")
    func parkGuardScheduledWakeup() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        s.runner.emit(Self.scheduleCall(
            s.f, "ScheduleWakeup", at: s.clock.now, input: ["delaySeconds": .int(1800), "prompt": .string("check CI")],
            output: "Next wakeup scheduled for 21:38:00 (in 1800s). Then end the turn."))
        #expect(await Self.eventually { await s.supervisor.armedSchedules(s.session.id).isArmed(at: s.clock.now) })
        try await s.idle(for: ParkSetup.window * 2)
        #expect(!s.parked, "a park would drop the wakeup, due in 10 minutes")
        try await s.idle(for: 1800 + AgentArmedSchedules.grace)
        await s.expectParked()

        // `stop: true` cancels the loop's pending wakeup.
        let c = try await parkSetup()
        defer { c.f.cleanUp() }
        c.runner.emit(Self.scheduleCall(
            c.f, "ScheduleWakeup", at: c.clock.now, input: ["delaySeconds": .int(3600)],
            output: "Next wakeup scheduled for 22:00:00 (in 3600s)."))
        // Armed first, so "not armed" below means the stop was read.
        #expect(await Self.eventually { await c.supervisor.armedSchedules(c.session.id).isArmed(at: c.clock.now) })
        c.runner.emit(Self.scheduleCall(
            c.f, "ScheduleWakeup", at: c.clock.now, input: ["stop": .bool(true)],
            output: "Loop stopped — cancelled 1 pending wakeup(s)."))
        #expect(await Self.eventually { await !c.supervisor.armedSchedules(c.session.id).isArmed(at: c.clock.now) })
        try await c.idle(for: ParkSetup.window)
        await c.expectParked()
    }

    @Test("park guard: a cron the agent armed keeps the runner until it is deleted; a failed call arms nothing")
    func parkGuardArmedCron() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        s.runner.emit(Self.scheduleCall(
            s.f, "CronCreate", at: s.clock.now, input: ["cron": .string("*/30 * * * *"), "prompt": .string("poll")],
            output: "Scheduled recurring job 7f3a9c21 (*/30 * * * *). Session-only (dies when Claude exits)."))
        #expect(await Self.eventually { await s.supervisor.armedSchedules(s.session.id).isArmed(at: s.clock.now) })
        try await s.idle(for: ParkSetup.window * 6)
        #expect(!s.parked, "an armed cron keeps it")
        s.runner.emit(Self.scheduleCall(
            s.f, "CronDelete", at: s.clock.now, input: ["id": .string("7f3a9c21")], output: "Deleted 7f3a9c21."))
        #expect(await Self.eventually { await !s.supervisor.armedSchedules(s.session.id).isArmed(at: s.clock.now) })
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()

        // In a turn, so its end says the call was read.
        let e = try await parkSetup()
        defer { e.f.cleanUp() }
        e.runner.emit(e.f.event("turn.started"))
        #expect(await Self.eventually { e.info().turnState == "running" })
        e.runner.emit(Self.scheduleCall(
            e.f, "CronCreate", at: e.clock.now, input: ["cron": .string("bad")], output: "Invalid cron", error: true))
        e.runner.emit(e.f.event("turn.completed"))
        #expect(await Self.eventually { e.info().turnState == "idle" })
        try await e.idle(for: ParkSetup.window)
        await e.expectParked()
    }

    @Test("after a crowd restart, what an adopted runner armed is read back: its own calls count, an earlier process's don't")
    func parkGuardSchedulesAfterRestart() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let clock = Clock()
        let start = clock.now  // `f.record`'s createdAt
        func call(_ tool: String, at: Date, output: String) -> AgentArmedSchedules.Call {
            AgentArmedSchedules.Call(
                itemID: UUID().uuidString, toolName: tool, completedAt: at, delaySeconds: 3600,
                cron: tool == "CronCreate" ? "0 * * * *" : nil, output: output)
        }
        let own = f.sessions.add(conversation: "conv-own")
        let earlierWakeup = f.sessions.add(conversation: "conv-earlier-wakeup")
        let earlierCron = f.sessions.add(conversation: "conv-earlier-cron")
        f.sessions.update {
            $0.scheduleCalls[own.id] = [call("CronCreate", at: start + 5, output: "Scheduled recurring job aa11bb22 (0 * * * *).")]
            // The process before this runner armed them, and took them along:
            // every cron is session-only, whatever `durable` said.
            $0.scheduleCalls[earlierWakeup.id] = [call("ScheduleWakeup", at: start - 60, output: "(in 3600s)")]
            $0.scheduleCalls[earlierCron.id] = [call(
                "CronCreate", at: start - 86_400, output: "Scheduled recurring job cc33dd44 (0 * * * *).")]
        }
        var runners: [UUID: FakeRunner] = [:]
        for (i, session) in [own, earlierWakeup, earlierCron].enumerated() {
            let record = try f.record(session.id, pid: 6_200 + Int32(i), startTime: 3)
            runners[session.id] = f.world.adopt(record, socket: f.directory.socketPath(session.id),
                                                recordPath: f.directory.recordPath(session.id))
        }
        let supervisor = f.supervisor(now: { clock.now })
        await supervisor.bootstrap()
        for session in [own, earlierWakeup, earlierCron] {
            #expect(supervisor.runnerInfo(session: session.id).state == .running)
        }
        clock.advance(ParkSetup.window)
        await supervisor.reap()
        #expect(await Self.eventually { runners[earlierWakeup.id]?.frames("shutdown").isEmpty == false },
                "an earlier process's wakeup died with it: parked")
        #expect(await Self.eventually { runners[earlierCron.id]?.frames("shutdown").isEmpty == false },
                "an earlier process's cron died with it: parked")
        #expect(runners[own.id]?.frames("shutdown").isEmpty == true, "its own cron, armed before the restart")
    }

    @Test("park guard: a queued message that isn't paused keeps the runner; a paused queue doesn't")
    func parkGuardQueuedMessage() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        let entry = AgentQueuedMessage(id: UUID(), text: "next", queuedAt: s.clock.now)
        s.f.sessions.update { $0.sessions[s.session.id]?.agentQueue = AgentMessageQueueState(entries: [entry]) }
        try await s.idle(for: ParkSetup.window * 6)
        #expect(!s.parked)
        #expect(s.parkedAt == nil)
        // Paused (after a Stop or a failed turn): nothing goes until the
        // operator sends, which starts a runner again.
        s.f.sessions.update {
            $0.sessions[s.session.id]?.agentQueue = AgentMessageQueueState(
                entries: [entry], paused: true, pauseReason: "stopped")
        }
        try await s.idle(for: 0)
        await s.expectParked()
    }

    @Test("park guard: an auto-respond prompt in flight, or held for a reason other than the runner, keeps it")
    func parkGuardAutoRespond() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        s.f.sessions.update { $0.autoRespondBusy = [s.session.id] }
        try await s.idle(for: ParkSetup.window * 6)
        #expect(!s.parked)
        #expect(s.parkedAt == nil)
        s.f.sessions.update { $0.autoRespondBusy = [] }
        try await s.idle(for: 0)
        await s.expectParked()
    }

    @Test("park guard: an open SDK view keeps the runner for up to 4 idle hours, then it parks anyway")
    func parkGuardOpenView() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        let viewed = AgentRuntimeSupervisor.Timing().viewedIdle
        #expect(viewed == 4 * 60 * 60)
        s.f.sessions.update { $0.viewers[s.session.id] = 2 }
        try await s.idle(for: ParkSetup.window)
        #expect(!s.parked, "someone is looking at it")
        try await s.idle(for: viewed - ParkSetup.window - 1)
        #expect(!s.parked, "not 4 hours yet")
        try await s.idle(for: 1)
        await s.expectParked()
    }

    @Test("a park adds nothing to the crash count and posts no \"Stopped when the runner exited\" notice")
    func parkIsNoCrash() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        let heard = Heard()
        await s.supervisor.onUnexpectedExit { heard.add($0) }
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
        try await Task.sleep(for: .milliseconds(50))
        #expect(heard.all.isEmpty, "restart recovery, which posts that notice, never hears of a park")
        let stored = await s.f.stored(s.session.id).compactMap { $0.event.objectValue }
        #expect(!stored.contains { $0["type"]?.stringValue == "notice" })
        let ended = stored.filter { $0["type"]?.stringValue == "session.ended" }
        #expect(ended.count == 1)
        #expect(ended.first?["payload"]?.objectValue?["reason"]?.stringValue == "stopped")
        // Two failures now don't reach the limit of 3: the park wasn't one.
        await s.supervisor.noteFailure(s.session.id, "one")
        await s.supervisor.noteFailure(s.session.id, "two")
        #expect(s.f.sessions.read { $0.fallbacks.isEmpty })
        #expect(s.f.sessions.read { $0.notifications.isEmpty })
    }

    @Test("a parked session's next start resumes its conversation by id and clears the park")
    func parkedSessionResumes() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
        let info = try await s.supervisor.start(session: s.session.id)
        #expect(info.state == .running && info.connected)
        let second = try #require(s.f.world.read { $0.runners.count == 2 ? $0.runners[1] : nil })
        let options = second.frames("start").first?["options"]?.objectValue
        #expect(options?["resume"]?.stringValue == "conv-parked")
        #expect(options?["continue"] == nil)
        #expect(s.parkedAt == nil)
        #expect(s.f.sessions.read { $0.parks.last.map { $0.1 == nil } } == true)
    }

    // MARK: Typing starts a parked session's agent

    /// Park it, then let the operator's typing start it: the runner typing started.
    private func warmedSetup(
        timing: AgentRuntimeSupervisor.Timing = Fixture.timing, configure: (@Sendable (FakeRunner) -> Void)? = nil
    ) async throws -> (s: ParkSetup, runner: FakeRunner, parkedAt: Date) {
        let s = try await parkSetup(timing: timing)
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
        let parkedAt = try #require(s.parkedAt)
        s.f.world.configure = configure
        #expect(await s.supervisor.warm(session: s.session.id))
        let runner = try #require(s.f.world.read { $0.runners.count == 2 ? $0.runners[1] : nil })
        return (s, runner, parkedAt)
    }

    final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [UUID] = []
        func add(_ id: UUID) { lock.withLock { ids.append(id) } }
        var all: [UUID] { lock.withLock { ids } }
    }

    @Test("typing starts a parked session's agent on its conversation and writes nothing; the message ends the park")
    func warmStartsParkedSession() async throws {
        let (s, runner, parkedAt) = try await warmedSetup()
        defer { s.f.cleanUp() }
        #expect(runner.frames("start").first?["options"]?.objectValue?["resume"]?.stringValue == "conv-parked")
        #expect(await Self.eventually { runner.frames("warm").count == 1 })
        #expect(runner.frames("message").isEmpty)
        #expect(s.info().state == .running && s.info().warmed)
        #expect(s.parkedAt == parkedAt, "still parked: only a message changes that")
        #expect(s.f.sessions.read { $0.parks.count } == 1)

        try await s.supervisor.send(
            session: s.session.id, content: [.text("hi")], attachments: [], commandID: UUID(), mode: .steer)
        #expect(runner.frames("message").count == 1)
        #expect(runner.frames.compactMap { $0["type"]?.stringValue }.filter { ["start", "warm", "message"].contains($0) }
            == ["start", "warm", "message"])
        #expect(s.parkedAt == nil)
        #expect(!s.info().warmed)
        // From here the ordinary window counts.
        try await s.idle(for: ParkSetup.window - 1)
        #expect(runner.frames("shutdown").isEmpty)
        #expect(s.f.world.read { $0.runners.count } == 2)
    }

    @Test("an agent typing started and no message used parks 5 minutes after the last key, view open or not, and stays so")
    func unusedWarmParksAgain() async throws {
        let (s, runner, parkedAt) = try await warmedSetup()
        defer { s.f.cleanUp() }
        let id = s.session.id
        let window = AgentRuntimeSupervisor.Timing().warmedIdle
        #expect(window == 300)
        s.f.sessions.update { $0.viewers[id] = 1 }
        try await s.idle(for: window - 1)
        #expect(await s.supervisor.warm(session: id), "they type on")
        try await s.idle(for: window - 1)
        #expect(runner.frames("shutdown").isEmpty, "the last key counts, not the first")
        try await s.idle(for: 1)
        #expect(await Self.eventually { s.info().state == .stopped })
        #expect(runner.frames("shutdown").first?["when"]?.stringValue == "now")
        #expect(s.parkedAt == parkedAt)
        #expect(s.f.sessions.read { $0.parks.count } == 1)
        #expect(s.f.sessions.read { $0.notifications.isEmpty && $0.fallbacks.isEmpty })

        // A hook ran for nothing once. It doesn't run again for more typing.
        #expect(await !s.supervisor.warm(session: id))
        #expect(s.f.world.read { $0.runners.count } == 2)
        // After a message, typing counts again.
        _ = try await s.supervisor.start(session: id)
        #expect(s.parkedAt == nil)
        try await s.idle(for: AgentRuntimeSupervisor.Timing().viewedIdle)
        #expect(await Self.eventually { s.info().state == .stopped })
        #expect(await s.supervisor.warm(session: id))
        #expect(s.f.world.read { $0.runners.count } == 4)
    }

    @Test("typing leaves every other session as it is: a runner that runs, one never parked, put aside, or crash-stopped")
    func warmLeavesTheRest() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        let id = s.session.id
        #expect(await !s.supervisor.warm(session: id), "its runner runs")
        #expect(!s.info().warmed)
        #expect(s.runner.frames("warm").isEmpty)
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
        let parked = try #require(s.f.sessions.read { $0.sessions[id] })
        func refused(_ why: String, _ change: (inout Session) -> Void) async {
            var changed = parked
            change(&changed)
            s.f.sessions.update { $0.sessions[id] = changed }
            #expect(await !s.supervisor.warm(session: id), "\(why)")
            s.f.sessions.update { $0.sessions[id] = parked }
        }
        await refused("paused") { $0.status = .paused }
        await refused("completed") { $0.status = .completed }
        await refused("archived") { $0.status = .archived }
        await refused("snoozed") { $0.snoozedUntil = SessionSnooze.indefiniteUntil }
        await refused("the crash limit stopped it") { $0.agentCrashStoppedAt = s.clock.now }
        await refused("never parked") { $0.agentParkedAt = nil }
        await refused("nothing to resume") { $0.harnessConversationID = nil }
        await refused("a terminal") { $0.agentRuntime = .terminal }
        #expect(await !s.supervisor.warm(session: UUID()), "no such session")
        #expect(s.f.world.read { $0.runners.count } == 1)
        // The SDK runtime turned off: refused like any start, and quietly.
        s.f.sessions.update { $0.flag = false }
        #expect(await !s.supervisor.warm(session: id))
        #expect(s.f.world.read { $0.runners.count } == 1)
        #expect(s.f.sessions.read { $0.notifications.isEmpty && $0.fallbacks.isEmpty })
    }

    @Test("a start for typing that fails is no crash, runs no recovery, and the message starts its own runner")
    func warmThatFailsCostsNothing() async throws {
        let s = try await parkSetup(timing: Fixture.fast)
        defer { s.f.cleanUp() }
        let id = s.session.id
        let heard = Heard()
        await s.supervisor.onUnexpectedExit { heard.add($0) }
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
        let parkedAt = s.parkedAt
        s.f.world.configure = { $0.answersHello = false }
        #expect(await !s.supervisor.warm(session: id))
        #expect(s.parkedAt == parkedAt)
        #expect(await !s.supervisor.warm(session: id), "not tried again for the next key")
        #expect(s.f.world.read { $0.runners.count } == 2)
        // The limit is 3: a counted failure would reach it here.
        await s.supervisor.noteFailure(id, "one")
        await s.supervisor.noteFailure(id, "two")
        #expect(s.f.sessions.read { $0.fallbacks.isEmpty && $0.notifications.isEmpty })
        s.f.world.configure = nil
        #expect(try await s.supervisor.start(session: id).state == .running)
        #expect(s.parkedAt == nil)
        #expect(heard.all.isEmpty)
    }

    @Test("a runner that dies while the operator still types is no crash and leaves the session parked")
    func warmedRunnerDies() async throws {
        let (s, runner, parkedAt) = try await warmedSetup()
        defer { s.f.cleanUp() }
        let id = s.session.id
        let heard = Heard()
        await s.supervisor.onUnexpectedExit { heard.add($0) }
        runner.crash()
        #expect(await Self.eventually { s.info().state == .stopped })
        try await Task.sleep(for: .milliseconds(50))
        #expect(heard.all.isEmpty, "recovery would start it again and write a notice")
        await s.supervisor.noteFailure(id, "one")
        await s.supervisor.noteFailure(id, "two")
        #expect(s.f.sessions.read { $0.fallbacks.isEmpty && $0.notifications.isEmpty })
        #expect(s.parkedAt == parkedAt)
        let reasons = await s.f.stored(id).compactMap { $0.event.objectValue }
            .filter { $0["type"]?.stringValue == "session.ended" }
            .compactMap { $0["payload"]?.objectValue?["reason"]?.stringValue }
        #expect(!reasons.contains("crashed"))
        #expect(await !s.supervisor.warm(session: id))
        #expect(try await s.supervisor.start(session: id).state == .running)

        // The same death once a message used it is a crash as ever.
        let third = try #require(s.f.world.read { $0.runners.last })
        third.crash()
        #expect(await Self.eventually { heard.all == [id] })
    }

    @Test("a runner that refuses `warm`, or never answers it, takes the message at once",
          arguments: [true, false])
    func warmNeverHoldsTheMessage(refuses: Bool) async throws {
        var timing = Fixture.timing
        timing.command = .seconds(60)
        let (s, runner, _) = try await warmedSetup(timing: timing) {
            if refuses { $0.failing["warm"] = "unknown command warm" } else { $0.silent = ["warm"] }
        }
        defer { s.f.cleanUp() }
        let sent = Task {
            try await s.supervisor.send(
                session: s.session.id, content: [.text("hi")], attachments: [], commandID: UUID(), mode: .steer)
        }
        #expect(await Self.eventually { runner.frames("message").count == 1 })
        try await sent.value
        #expect(s.parkedAt == nil)
        #expect(s.f.sessions.read { $0.fallbacks.isEmpty && $0.notifications.isEmpty })
    }

    @Test("a message sent while typing's runner starts waits for that runner and is the only one")
    func messageDuringWarmStart() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        let id = s.session.id
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
        s.f.world.configure = { $0.receiveDelay = 0.1 }
        let warm = Task { await s.supervisor.warm(session: id) }
        #expect(await Self.eventually { s.info().state == .starting })
        #expect(s.info().warmed)
        #expect(try await s.supervisor.start(session: id).state == .running)
        try await s.supervisor.send(
            session: id, content: [.text("hi")], attachments: [], commandID: UUID(), mode: .steer)
        _ = await warm.value
        let runner = try #require(s.f.world.read { $0.runners.count == 2 ? $0.runners[1] : nil })
        #expect(runner.frames("start").count == 1)
        #expect(runner.frames("message").count == 1)
        #expect(s.parkedAt == nil)
        #expect(!s.info().warmed)
    }

    @Test("two tabs typing at once start one runner, and its agent once")
    func twoTabsWarmOnce() async throws {
        let s = try await parkSetup()
        defer { s.f.cleanUp() }
        let id = s.session.id
        try await s.idle(for: ParkSetup.window)
        await s.expectParked()
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<6 { group.addTask { await s.supervisor.warm(session: id) } }
            for await answer in group { #expect(answer) }
        }
        let runner = try #require(s.f.world.read { $0.runners.count == 2 ? $0.runners[1] : nil })
        #expect(await Self.eventually { runner.frames("warm").count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(runner.frames("warm").count == 1)
    }

    @Test("a stop, a snooze, a complete or an archive ends the agent typing started, as it does any other")
    func warmedRunnerObeysTheOperator() async throws {
        for change in ["stop", "snooze", "complete", "archive"] {
            let (s, runner, parkedAt) = try await warmedSetup()
            defer { s.f.cleanUp() }
            let id = s.session.id
            switch change {
            case "stop": try await s.supervisor.stop(session: id, reason: "stopped")
            case "snooze": s.f.sessions.update { $0.sessions[id]?.snoozedUntil = SessionSnooze.indefiniteUntil }
            case "complete": s.f.sessions.update { $0.sessions[id]?.status = .completed }
            default: s.f.sessions.update { $0.sessions[id]?.status = .archived }
            }
            try await s.idle(for: change == "complete" ? AgentRuntimeSupervisor.Timing().warmedIdle : 1)
            #expect(await Self.eventually { s.info().state == .stopped }, "\(change)")
            #expect(!runner.frames("shutdown").isEmpty, "\(change)")
            #expect(s.parkedAt == parkedAt, "\(change)")
            #expect(s.f.sessions.read { $0.parks.count } == 1, "\(change)")
            #expect(s.f.sessions.read { $0.fallbacks.isEmpty && $0.notifications.isEmpty }, "\(change)")
        }
    }

    @Test("an interrupt reaches an agent typing started and uses nothing; the message still goes")
    func interruptDuringWarm() async throws {
        let (s, runner, parkedAt) = try await warmedSetup { $0.answers["interrupt"] = ["idle": .bool(true)] }
        defer { s.f.cleanUp() }
        try await s.supervisor.interrupt(session: s.session.id, commandID: "stop-1")
        #expect(runner.frames("interrupt").count == 1)
        #expect(s.parkedAt == parkedAt)
        try await s.supervisor.send(
            session: s.session.id, content: [.text("hi")], attachments: [], commandID: UUID(), mode: .steer)
        #expect(runner.frames("message").count == 1)
    }

    @Test("a crowd restart while the operator types keeps the runner, which then parks by the ordinary rule")
    func restartDuringWarm() async throws {
        let (s, runner, _) = try await warmedSetup()
        defer { s.f.cleanUp() }
        let id = s.session.id
        await s.supervisor.detachAll()
        let second = s.f.supervisor(now: { s.clock.now })
        await second.bootstrap()
        #expect(second.runnerInfo(session: id).state == .running)
        #expect(s.parkedAt == nil)
        #expect(await !second.warm(session: id), "it runs already")
        try await second.send(
            session: id, content: [.text("hi")], attachments: [], commandID: UUID(), mode: .steer)
        #expect(runner.frames("message").count == 1)
        #expect(s.f.world.read { $0.runners.count } == 2)
        s.clock.advance(ParkSetup.window)
        await second.reap()
        #expect(await Self.eventually { second.runnerInfo(session: id).state == .stopped })
    }

    @Test("a crowd restart leaves a parked session parked, and clears a park a still-running runner outlived")
    func parkSurvivesRestart() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let parkedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let parked = f.sessions.add(conversation: "conv-a")
        let outlived = f.sessions.add(conversation: "conv-b")
        f.sessions.update {
            $0.sessions[parked.id]?.agentParkedAt = parkedAt
            $0.sessions[outlived.id]?.agentParkedAt = parkedAt
            $0.sessions[parked.id]?.agentCrashStoppedAt = parkedAt
            $0.sessions[outlived.id]?.agentCrashStoppedAt = parkedAt
        }
        // crowd recorded the second park and exited before it stopped the runner.
        let record = try f.record(outlived.id, pid: 6_100, startTime: 3)
        let runner = f.world.adopt(record, socket: f.directory.socketPath(outlived.id),
                                   recordPath: f.directory.recordPath(outlived.id))
        let supervisor = f.supervisor()
        await supervisor.bootstrap()
        #expect(supervisor.runnerInfo(session: parked.id).state == .stopped)
        #expect(f.sessions.read { $0.sessions[parked.id]?.agentParkedAt } == parkedAt, "still parked")
        #expect(f.world.read { $0.launches.isEmpty }, "nothing started for it")
        #expect(supervisor.runnerInfo(session: outlived.id).state == .running)
        #expect(runner.frames("shutdown").isEmpty)
        #expect(f.sessions.read { $0.sessions[outlived.id]?.agentParkedAt } == nil, "its runner runs on")
        // A crash limit's stop (crow#2037) outlives crowd the same way.
        #expect(f.sessions.read { $0.sessions[parked.id]?.agentCrashStoppedAt } == parkedAt)
        #expect(f.sessions.read { $0.sessions[outlived.id]?.agentCrashStoppedAt } == nil)
    }

    @Test("a socket path past sun_path is refused with the reason")
    func socketPathTooLong() async throws {
        let f = try Fixture(rtPath: String(repeating: "deep/", count: 16) + "rt")
        defer { f.cleanUp() }
        let session = f.sessions.add()
        do {
            _ = try await f.supervisor().start(session: session.id)
            Issue.record("start should have been refused")
        } catch AgentRuntimeError.refused(let why) {
            #expect(why.contains("Unix sockets allow"))
        }
        #expect(f.world.read { $0.launches.isEmpty })
    }

    // MARK: - Events

    @Test("events are stored, then acked; the conversation id is persisted")
    func eventsStoredThenAcked() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        runner.emit(f.event("session.started", ["conversation_id": .string("conv-9")]))
        runner.emit(f.event("turn.started"))
        runner.emit(f.event("turn.completed"))
        #expect(await Self.eventually { runner.snapshot { $0.acked } == 3 })
        let stored = await f.stored(session.id)
        #expect(stored.map(\.runnerSeq) == [1, 2, 3])
        #expect(stored.map(\.eventID) == (1...3).map { "\(runner.runnerID):\($0)" })
        #expect(f.sessions.read { $0.conversations[session.id] } == ["conv-9"])
        #expect(runner.snapshot { $0.journal.isEmpty })
    }

    @Test("a dropped connection: crowd reconnects with backoff and the journal is resent past the last stored event")
    func journalResendAfterDroppedAck() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        // The runner loses crowd's acks for 1 and 2 …
        runner.snapshot { $0.dropAcks = true }
        runner.emit(f.event("turn.started"))
        runner.emit(f.event("item.upserted", ["item_id": .string("a")]))
        #expect(await Self.eventually { await f.stored(session.id).count == 2 })
        #expect(runner.snapshot { $0.acked } == 0)
        // … the connection drops, and an event comes while nobody listens.
        runner.snapshot { $0.dropAcks = false }
        runner.drop()
        runner.emit(f.event("turn.completed"))
        #expect(await Self.eventually { runner.snapshot { $0.connections == 2 && $0.acked == 3 } })
        let stored = await f.stored(session.id)
        #expect(stored.map(\.runnerSeq) == [1, 2, 3])
        let hellos = runner.frames("hello")
        #expect(hellos.last?["ack_through"]?.intValue == 2)
        // Set when the reconnect resumes, which can be after the resend is acked.
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .running })
        #expect(f.world.read { $0.signals.isEmpty })
    }

    // MARK: - Reattach

    @Test("a rebuilt crowd reattaches to the running runner and resumes from the sink")
    func reattachAfterRebuild() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let first = f.supervisor()
        _ = try await first.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        runner.emit(f.event("turn.started"))
        runner.emit(f.event("item.upserted", ["item_id": .string("a")]))
        #expect(await Self.eventually { runner.snapshot { $0.acked } == 2 })

        // crowd exits: connections close, the runner keeps going.
        await first.detachAll()
        #expect(await Self.eventually { !runner.isConnected })
        runner.emit(f.event("item.upserted", ["item_id": .string("b")]))
        runner.emit(f.event("turn.completed"))

        let second = f.supervisor()
        await second.bootstrap()
        let info = second.runnerInfo(session: session.id)
        #expect(info.state == .running)
        #expect(info.runnerID == runner.runnerID)
        #expect(info.connected)
        #expect(await Self.eventually { runner.snapshot { $0.acked } == 4 })
        #expect(await f.stored(session.id).map(\.runnerSeq) == [1, 2, 3, 4])
        #expect(runner.frames("hello").last?["ack_through"]?.intValue == 2)
        #expect(f.world.read { $0.signals.isEmpty })
        #expect(f.world.read { $0.launches.count } == 1)

        // The reattached runner is not crowd's child: its exit shows as a
        // closed connection and a gone pid.
        runner.crash()
        #expect(await Self.eventually { second.runnerInfo(session: session.id).state == .stopped })
        #expect(await f.storedTypes(session.id).last == "session.ended")
        #expect(!exists(f.directory.recordPath(session.id)))
    }

    @Test("a failed commit is never acked: crowd reconnects, and the sink commits what it holds again")
    func failedStoreIsResent() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let sink = TestSink()
        let supervisor = f.supervisor(sink: sink)
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        // Three commits in a row fail. A failure costs the connection it
        // happened on; two can land on one connection.
        await sink.fail("\(runner.runnerID):2", times: 3)
        runner.emit(f.event("turn.started"))
        runner.emit(f.event("item.upserted", ["item_id": .string("a")]))
        runner.emit(f.event("turn.completed"))

        #expect(await Self.eventually { runner.snapshot { $0.acked } == 3 })
        #expect(await sink.events(session: session.id).map(\.runnerSeq) == [1, 2, 3])
        #expect((3...4).contains(runner.snapshot { $0.connections }), "each failure closed its connection")
        // The sink kept the failed event: three failed commits, then one that stored it.
        #expect(await sink.attempts.filter { $0 == "\(runner.runnerID):2" }.count == 4)
        #expect(runner.frames("hello").last?["ack_through"]?.intValue == 1)
        // No ack ever covered the failed event before it was stored.
        let acks = runner.frames("ack").compactMap { $0["through"]?.intValue }
        #expect(acks.first == 1)
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .running })
    }

    @Test("a connection dropped while an event is being stored: it is stored once, and the rest follow in order")
    func dropMidStoreStoresOnceInOrder() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let sink = TestSink()
        let supervisor = f.supervisor(sink: sink)
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        let first = "\(runner.runnerID):1"
        await sink.hold(first)
        runner.emit(f.event("turn.started"))
        #expect(await Self.eventually { await sink.isHolding(first) })
        runner.drop()
        runner.emit(f.event("turn.completed"))
        await sink.release(first)

        #expect(await Self.eventually { runner.snapshot { $0.acked } == 2 })
        #expect(await sink.events(session: session.id).map(\.runnerSeq) == [1, 2])
        #expect(await sink.attempts.filter { $0 == first }.count == 1)
    }

    @Test("a dead runner's journal the sink can't take is kept, then stored before the next runner starts")
    func unstoredJournalIsKept() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let record = try f.record(session.id, pid: 99_999, startTime: 5)
        let lines = [
            #"{"runner_seq":1,"event_id":"\#(record.runnerID):1","event":{"type":"turn.started"}}"#,
            #"{"runner_seq":2,"event_id":"\#(record.runnerID):2","event":{"type":"turn.completed"}}"#,
        ]
        try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: f.directory.journalPath(session.id)))
        let sink = TestSink()
        await sink.failAll(true)
        let supervisor = f.supervisor(sink: sink)
        await supervisor.bootstrap()
        #expect(!exists(f.directory.recordPath(session.id)))
        #expect(exists(f.directory.journalPath(session.id)), "kept for the next try")

        // Still failing: start refuses rather than letting a new runner
        // journal over the old events.
        await #expect(throws: AgentRuntimeError.self) { try await supervisor.start(session: session.id) }
        #expect(f.world.read { $0.launches.isEmpty })

        await sink.failAll(false)
        _ = try await supervisor.start(session: session.id)
        let stored = await sink.events(session: session.id)
        #expect(stored.prefix(2).map(\.eventID) == ["\(record.runnerID):1", "\(record.runnerID):2"])
        // The runner wrote no session.ended: crowd's follows its events,
        // before the next runner's (crow#1695).
        #expect(stored.dropFirst(2).first?.runnerID == AgentRuntimeStoredEvent.crowdRunnerID)
        #expect(stored.dropFirst(2).first?.event.objectValue?["type"]?.stringValue == "session.ended")
        #expect(f.world.read { $0.launches.count } == 1)
    }

    @Test("a start that adopts a runner before bootstrap reaches it isn't adopted twice")
    func startBeforeBootstrapAdoptsOnce() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let first = f.supervisor()
        _ = try await first.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        await first.detachAll()
        #expect(await Self.eventually { !runner.isConnected })

        let second = f.supervisor()
        let info = try await second.start(session: session.id)
        #expect(info.runnerID == runner.runnerID)
        await second.bootstrap()
        #expect(runner.snapshot { $0.connections } == 2)
        try await second.interrupt(session: session.id, commandID: "i-1")
        #expect(runner.frames("interrupt").count == 1)
        #expect(f.world.read { $0.launches.count } == 1)
    }

    @Test("a dead runner's files go, and its unacked journal is stored first")
    func staleRecordCleanup() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let record = try f.record(session.id, pid: 99_999, startTime: 5)
        let lines = [
            #"{"runner_seq":1,"event_id":"\#(record.runnerID):1","event":{"type":"turn.started"}}"#,
            #"{"ack":1}"#,
            #"{"runner_seq":2,"event_id":"\#(record.runnerID):2","event":{"type":"item.upserted"}}"#,
            #"{"runner_seq":3,"event_id":"\#(record.runnerID):3","event":{"type":"turn.completed"}}"#,
            #"{"runner_seq":4,"event_id":"torn"#,
        ]
        try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: f.directory.journalPath(session.id)))
        // Litter: a socket with no record, and a bundle no record names.
        FileManager.default.createFile(atPath: f.directory.socketPath(UUID()), contents: Data())
        try FileManager.default.createDirectory(
            at: f.directory.bundles.appendingPathComponent("0.0.1-old"), withIntermediateDirectories: true)

        await f.supervisor().bootstrap()
        // Then crowd's session.ended: nothing saw the runner go (crow#1695).
        #expect(await f.stored(session.id).map(\.runnerSeq) == [2, 3, 0])
        #expect(await f.storedTypes(session.id).last == "session.ended")
        #expect(!exists(f.directory.recordPath(session.id)))
        #expect(!exists(f.directory.journalPath(session.id)))
        #expect(f.directory.sessionsWith(ext: "sock").isEmpty)
        #expect(!exists(f.directory.bundles.appendingPathComponent("0.0.1-old").path))
        #expect(f.world.read { $0.signals.isEmpty })
    }

    @Test("a dead runner's journal is stored from the sink's last event: one stored but not acked isn't stored twice")
    func deadRunnerJournalSkipsStoredEvents() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let record = try f.record(session.id, pid: 99_998, startTime: 5)
        // crowd stored 1 and 2, but only the ack for 1 reached the journal.
        for seq in 1...2 {
            try await f.sink.store(AgentRuntimeStoredEvent(
                sessionID: session.id, eventID: "\(record.runnerID):\(seq)", runnerID: record.runnerID,
                runnerSeq: seq, event: f.event("item.upserted")))
        }
        let lines = [
            #"{"runner_seq":1,"event_id":"\#(record.runnerID):1","event":{"type":"turn.started"}}"#,
            #"{"ack":1}"#,
            #"{"runner_seq":2,"event_id":"\#(record.runnerID):2","event":{"type":"item.upserted"}}"#,
            #"{"runner_seq":3,"event_id":"\#(record.runnerID):3","event":{"type":"turn.completed"}}"#,
        ]
        try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: f.directory.journalPath(session.id)))
        await f.supervisor().bootstrap()
        #expect(await f.stored(session.id).map(\.runnerSeq) == [1, 2, 3, 0])
        #expect(!exists(f.directory.journalPath(session.id)))
    }

    @Test("a runner that died while crowd was away ends with crowd's session.ended after its journal, unless it wrote its own")
    func deadRunnerGetsSessionEnded() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        func journal(_ id: UUID, _ runnerID: String, _ types: [String]) throws {
            let lines = types.enumerated().map { i, type in
                #"{"runner_seq":\#(i + 1),"event_id":"\#(runnerID):\#(i + 1)","event":{"type":"\#(type)"}}"#
            }
            try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: f.directory.journalPath(id)))
        }
        // Killed while its task ran: its journal just stops.
        let killed = f.sessions.add()
        let a = try f.record(killed.id, pid: 99_991, startTime: 5)
        try journal(killed.id, a.runnerID, ["task.updated"])
        // Stopped on its own: its last event is its own session.ended.
        let stopped = f.sessions.add()
        let b = try f.record(stopped.id, pid: 99_992, startTime: 5)
        try journal(stopped.id, b.runnerID, ["turn.completed", "session.ended"])
        // Killed with everything acked: no journal at all.
        let quiet = f.sessions.add()
        _ = try f.record(quiet.id, pid: 99_993, startTime: 5)
        // A journal an earlier drain couldn't store, its record gone.
        let orphan = f.sessions.add()
        try journal(orphan.id, AgentRunnerRecord.newRunnerID(), ["item.upserted"])

        await f.supervisor().bootstrap()
        #expect(await f.storedTypes(killed.id) == ["task.updated", "session.ended"])
        let ended = try #require(await f.stored(killed.id).last)
        #expect(ended.runnerID == AgentRuntimeStoredEvent.crowdRunnerID)
        #expect(ended.event.objectValue?["payload"]?.objectValue?["reason"]?.stringValue == "crashed")
        #expect(await f.storedTypes(stopped.id) == ["turn.completed", "session.ended"])
        #expect(await f.stored(stopped.id).allSatisfy { $0.runnerID == b.runnerID }, "no second one")
        #expect(await f.storedTypes(quiet.id) == ["session.ended"])
        #expect(await f.storedTypes(orphan.id) == ["item.upserted", "session.ended"])
        #expect(await f.stored(orphan.id).last?.runnerID == AgentRuntimeStoredEvent.crowdRunnerID)
        #expect(f.world.read { $0.signals.isEmpty })
    }

    @Test("what a runner ran while crowd was away ends with it in the store: its tasks and the calls that launched them")
    func deadRunnerTasksEndInTheStore() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = try AgentEventStore.inMemory()
        let session = f.sessions.add()
        let record = try f.record(session.id, pid: 99_994, startTime: 5)
        // A turn launched a background command and a Monitor, then ended;
        // both ran on when the runner was killed with crowd down.
        let at = "2026-12-08T19:00:00.000Z"
        func call(_ id: String, _ tool: String) -> AgentRuntimeEventBody {
            .itemUpserted(AgentRuntimeItem(
                itemID: id, turnID: "turn:1", kind: .toolCall, status: .running, startedAt: at,
                toolName: tool, toolKind: .command))
        }
        func task(_ id: String, _ kind: AgentTaskKind, _ item: String) -> AgentRuntimeEventBody {
            .taskUpdated(AgentRuntimeTask(
                taskID: id, kind: kind, status: .running, description: id, itemID: item,
                startedAt: at, isBackgrounded: true))
        }
        let bodies: [AgentRuntimeEventBody] = [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            call("item:claude:toolu_bg1", "Bash"),
            task("bg1", .shell, "item:claude:toolu_bg1"),
            call("item:claude:toolu_mon1", "Monitor"),
            task("mon1", .monitor, "item:claude:toolu_mon1"),
            .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:1", status: .completed,
                usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10)),
        ]
        var lines: [String] = []
        for (i, body) in bodies.enumerated() {
            let event = String(decoding: try JSONEncoder().encode(
                AgentRuntimeEvent(sessionID: session.id, at: at, body: body)), as: UTF8.self)
            lines.append(#"{"runner_seq":\#(i + 1),"event_id":"\#(record.runnerID):\#(i + 1)","event":\#(event)}"#)
        }
        try Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: f.directory.journalPath(session.id)))

        await f.supervisor(sink: StoreAgentRuntimeEventSink(store: store, publish: { _, _ in })).bootstrap()
        #expect(try await store.tasks(session: session.id).isEmpty, "nothing still running")
        let tasks = try await store.tasks(session: session.id, includeEnded: true)
        #expect(tasks.map(\.taskID) == ["bg1", "mon1"])
        #expect(tasks.map(\.status) == [.interrupted, .interrupted])
        let items = try await store.snapshot(session: session.id).items
        #expect(items.map(\.item.itemID) == ["item:claude:toolu_bg1", "item:claude:toolu_mon1"])
        #expect(items.map(\.item.status) == [.interrupted, .interrupted])
        await store.close()
    }

    @Test("a live pid with another start time is a reused pid: never signalled, never connected")
    func pidReuseRejected() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        _ = try f.record(session.id, pid: 4_242, startTime: 111)
        f.world.setAlive(4_242, startTime: 999)
        let supervisor = f.supervisor()
        await supervisor.bootstrap()
        #expect(!exists(f.directory.recordPath(session.id)))
        #expect(f.world.read { $0.signals.isEmpty })
        #expect(f.world.read { $0.connectAttempts[f.directory.socketPath(session.id)] } == nil)
        #expect(supervisor.runnerInfo(session: session.id).state == .stopped)
    }

    @Test("a live runner that doesn't answer in time gets SIGTERM, then SIGKILL")
    func unresponsiveRunnerIsKilled() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let record = try f.record(session.id, pid: 5_151, startTime: 7)
        let runner = f.world.adopt(record, socket: f.directory.socketPath(session.id), recordPath: f.directory.recordPath(session.id))
        runner.answersHello = false
        runner.ignoresSigterm = true
        await f.supervisor(timing: Fixture.fast).bootstrap()
        #expect(f.world.read { $0.signals.map(\.signal) } == [SIGTERM, SIGKILL])
        #expect(f.world.read { $0.signals.allSatisfy { $0.pid == 5_151 } })
        #expect(!exists(f.directory.recordPath(session.id)))
        #expect(await f.storedTypes(session.id) == ["session.ended"])
    }

    @Test("deleted, archived and terminal sessions' runners get shutdown at startup; a completed one's is kept")
    func retiredSessionsShutDown() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let completed = f.sessions.add(status: .completed)
        let archived = f.sessions.add(status: .archived)
        let terminal = f.sessions.add(runtime: .terminal)
        let deleted = UUID()
        let live = f.sessions.add()
        var runners: [UUID: FakeRunner] = [:]
        for (i, id) in [completed.id, archived.id, terminal.id, deleted, live.id].enumerated() {
            let record = try f.record(id, pid: Int32(6_000 + i), startTime: 3)
            runners[id] = f.world.adopt(record, socket: f.directory.socketPath(id), recordPath: f.directory.recordPath(id))
        }
        let supervisor = f.supervisor()
        await supervisor.bootstrap()
        for id in [archived.id, terminal.id, deleted] {
            let runner = try #require(runners[id])
            #expect(runner.frames("shutdown").first?["when"]?.stringValue == "now")
            #expect(runner.snapshot { $0.exited })
            #expect(!exists(f.directory.recordPath(id)))
        }
        // crow#1685: a completed session's agent stays open to the operator
        // until it has been idle a while; the reaper retires it then.
        for id in [live.id, completed.id] {
            #expect(runners[id]?.frames("shutdown").isEmpty == true)
            #expect(supervisor.runnerInfo(session: id).state == .running)
        }
        #expect(f.world.read { $0.signals.isEmpty })
    }

    @Test("a runner found mid-shutdown is seen out, even when its socket closes before it exits")
    func closingRunnerIsSeenOut() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let record = try f.record(session.id, pid: 6_100, startTime: 3)
        let runner = f.world.adopt(record, socket: f.directory.socketPath(session.id), recordPath: f.directory.recordPath(session.id))
        runner.lingerAfterClose = 0.3
        runner.beginClosing()
        let supervisor = f.supervisor()
        await supervisor.bootstrap()
        #expect(await Self.eventually { runner.snapshot { $0.exited } })
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .stopped })
        #expect(await f.storedTypes(session.id).last == "session.ended")
        #expect(f.world.read { $0.signals.isEmpty })
    }

    @Test("a runner on another protocol stops once idle, and a fresh one resumes by id")
    func otherProtocolIsReplacedWhenIdle() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(conversation: "conv-old")
        let record = try f.record(session.id, pid: 7_001, startTime: 9)
        let old = f.world.adopt(record, socket: f.directory.socketPath(session.id), recordPath: f.directory.recordPath(session.id))
        old.protocolVersion = 99
        old.turnRunning = true
        // Busy: `shutdown` is handled a moment after crowd sends it.
        old.receiveDelay = 0.05
        let supervisor = f.supervisor()
        await supervisor.bootstrap()
        // Sent without waiting for an answer, so it lands after bootstrap returns.
        #expect(await Self.eventually { !old.frames("shutdown").isEmpty })
        let shutdown = try #require(old.frames("shutdown").first)
        #expect(shutdown["when"]?.stringValue == "idle")
        #expect(supervisor.runnerInfo(session: session.id).state == .replacing)
        #expect(!old.snapshot { $0.exited })

        // The turn ends; the old runner exits; a fresh one takes over.
        old.turnEnded()
        #expect(await Self.eventually { f.world.read { $0.launches.count } == 1 })
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .running })
        let fresh = try #require(f.world.read { $0.runners.last })
        #expect(fresh !== old)
        #expect(fresh.frames("start").first?["options"]?.objectValue?["resume"]?.stringValue == "conv-old")
    }

    @Test("an OpenCode runner from before Crow refused the hosted model is replaced once idle; no other agent's is")
    func olderOpencodeRunnerIsReplaced() async throws {
        // With a model chosen too: it could go back to the default later.
        for (agent, refuses, model, replaced) in [
            (AgentKind.openCode, false, String?.none, true), (.openCode, false, "anthropic/claude-opus-5-6", true),
            (.openCode, true, nil, false), (.claudeCode, false, nil, false), (.codex, false, nil, false),
        ] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let supervisor = opencodeSupervisor(f)
            let session = f.sessions.add(agent: agent, conversation: "ses_1", model: model)
            var record = try f.record(session.id, pid: 7_009, startTime: 9)
            record.harness = try #require(session.sdkHarness).rawValue
            try f.directory.replaceRecord(record)
            let old = f.world.adopt(record, socket: f.directory.socketPath(session.id), recordPath: f.directory.recordPath(session.id))
            old.started = true
            old.turnRunning = true
            old.refusesHostedModel = refuses
            old.receiveDelay = 0.05
            await supervisor.bootstrap()
            #expect(supervisor.runnerInfo(session: session.id).state == (replaced ? .replacing : .running), "\(agent) \(refuses)")
            guard replaced else {
                #expect(old.frames("shutdown").isEmpty)
                continue
            }
            #expect(await Self.eventually { !old.frames("shutdown").isEmpty })
            #expect(old.frames("shutdown").first?["when"]?.stringValue == "idle")
            old.turnEnded()
            #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .running })
            let fresh = try #require(f.world.read { $0.runners.last })
            #expect(fresh !== old)
            #expect(fresh.frames("start").first?["options"]?.objectValue?["resume"]?.stringValue == "ses_1")
            #expect(f.sessions.read { $0.fallbacks.isEmpty && $0.notifications.isEmpty }, "no crash, no terminal")
        }
    }

    /// crow#1875 review round 6: the reviewer's reproduction. The primary
    /// Manager's agent changed from Claude Code to Codex (its conversation id
    /// cleared) while its Claude runner lived on through a crowd restart.
    @Test("a runner left from before the session's agent changed records no conversation, and a fresh one starts the new agent")
    func runnerOfTheOldAgentIsReplacedWhenIdle() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        let session = f.sessions.add(kind: .manager, agent: .codex)
        let record = try f.record(session.id, pid: 7_003, startTime: 9)
        #expect(AgentRuntimeSupervisor.harness(of: record) == .claude)
        let old = f.world.adopt(record, socket: f.directory.socketPath(session.id), recordPath: f.directory.recordPath(session.id))
        old.started = true
        old.turnRunning = true
        old.sdkSessionID = "claude-conv-1"
        old.receiveDelay = 0.05
        let supervisor = codexSupervisor(f)
        await supervisor.bootstrap()
        #expect(await Self.eventually { !old.frames("shutdown").isEmpty })
        #expect(old.frames("shutdown").first?["when"]?.stringValue == "idle", "it finishes its turn first")
        #expect(supervisor.runnerInfo(session: session.id).state == .replacing)
        #expect(f.sessions.read { $0.conversations[session.id] } == nil, "the Claude id isn't the Codex session's")
        #expect(f.sessions.read { $0.sessions[session.id]?.harnessConversationID } == nil)

        old.turnEnded()
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .running })
        let fresh = try #require(f.world.read { $0.runners.last })
        #expect(fresh !== old)
        let options = try #require(fresh.frames("start").first?["options"]?.objectValue)
        #expect(options["harness"]?.stringValue == "codex")
        #expect(options["resume"] == nil, "a new Codex thread")
    }

    /// crow#1875 review round 7: the new agent's runner can be refused (an
    /// agent the SDK runtime doesn't run, a Codex this host can't start). The
    /// Manager launch that reattached the old runner has already returned, so
    /// the supervisor moves the session to the terminal itself.
    @Test("a refused replacement for the new agent moves the session to the terminal runtime")
    func refusedReplacementFallsBackToTheTerminal() async throws {
        let noCodex: Result<AgentRuntimeSupervisor.Tools, AgentRuntimeError> = .failure(
            .refused("Codex (codex) was not found on the machine running crowd."))
        let noOpencode: Result<AgentRuntimeSupervisor.Tools, AgentRuntimeError> = .failure(
            .refused("OpenCode (opencode) was not found on the machine running crowd."))
        // The last case's runner also speaks another protocol (review round 8):
        // it is replaced for that, and the agent change still falls back.
        let cases: [(AgentKind, Result<AgentRuntimeSupervisor.Tools, AgentRuntimeError>?, Int)] = [
            (.cursor, nil, 1), (.codex, noCodex, 1), (.cursor, nil, 99), (.openCode, noOpencode, 1),
        ]
        for (agent, codex, protocolVersion) in cases {
            let f = try Fixture()
            defer { f.cleanUp() }
            let session = f.sessions.add(kind: .manager, agent: agent)
            let record = try f.record(session.id, pid: 7_005, startTime: 9)
            let old = f.world.adopt(record, socket: f.directory.socketPath(session.id), recordPath: f.directory.recordPath(session.id))
            old.started = true
            old.turnRunning = true
            old.protocolVersion = protocolVersion
            let supervisor = codexSupervisor(f, codex: codex)
            await supervisor.bootstrap()
            #expect(supervisor.runnerInfo(session: session.id).state == .replacing, "\(agent)")
            #expect(f.sessions.read { $0.fallbacks }.isEmpty, "not while the old runner finishes its turn")

            old.turnEnded()
            #expect(await Self.eventually { f.sessions.read { $0.fallbacks } == [session.id] }, "\(agent)")
            #expect(f.sessions.read { $0.sessions[session.id]?.agentRuntime } == .terminal)
            #expect(f.world.read { $0.launches.isEmpty }, "no runner for an agent it can't start")
            // The notice is stored after the move: wait for it too (review round 8).
            func notice() async -> String? {
                await f.stored(session.id).compactMap { $0.event.objectValue?["payload"]?.objectValue }
                    .first { $0["code"]?.stringValue == "runtime_fallback" }?["text"]?.stringValue
            }
            #expect(await Self.eventually { await notice() != nil }, "\(agent), protocol \(protocolVersion)")
            #expect(await notice()?.contains("agent changed") == true, "\(agent)")
        }
    }

    @Test("when the agent changes after the reattach, the old runner's ids aren't recorded and the next start replaces it")
    func agentChangeAfterTheReattach() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        let session = f.sessions.add(kind: .manager, agent: .claudeCode, conversation: "claude-conv-1")
        let record = try f.record(session.id, pid: 7_004, startTime: 9)
        let old = f.world.adopt(record, socket: f.directory.socketPath(session.id), recordPath: f.directory.recordPath(session.id))
        old.started = true
        old.turnRunning = true
        old.sdkSessionID = "claude-conv-1"
        let supervisor = codexSupervisor(f)
        await supervisor.bootstrap()
        #expect(supervisor.runnerInfo(session: session.id).state == .running, "still Claude Code's: it keeps running")

        // `ensureManagerSession` picks up the new agent setting.
        f.sessions.update { _ = $0.sessions[session.id]?.applyAgentKind(.codex) }
        old.emit(f.event("session.started", ["conversation_id": .string("claude-conv-2"), "harness": .string("claude")]))
        // A connection's frames are handled one after another: once the next
        // event is stored, session.started has been handled.
        old.emit(f.event("item.upserted", ["item_id": .string("after")]))
        #expect(await Self.eventually { await f.storedTypes(session.id).contains("item.upserted") })
        #expect(f.sessions.read { $0.sessions[session.id]?.harnessConversationID } == nil)
        #expect(f.sessions.read { $0.conversations[session.id] } == ["claude-conv-1"], "only the id from before the change")

        // The Manager's start, as `startSDKManagers` makes it.
        _ = try await supervisor.start(session: session.id)
        #expect(await Self.eventually { !old.frames("shutdown").isEmpty })
        #expect(old.frames("shutdown").first?["when"]?.stringValue == "idle")
        old.turnEnded()
        #expect(await Self.eventually {
            f.world.read { $0.runners.last } !== old && supervisor.runnerInfo(session: session.id).state == .running
        })
        let fresh = try #require(f.world.read { $0.runners.last })
        let options = try #require(fresh.frames("start").first?["options"]?.objectValue)
        #expect(options["harness"]?.stringValue == "codex")
        #expect(options["resume"] == nil)
    }

    @Test("a compatible runner from an older crowd keeps running")
    func compatibleRunnerKeepsRunning() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let record = try f.record(session.id, pid: 7_002, startTime: 9)
        let runner = f.world.adopt(record, socket: f.directory.socketPath(session.id), recordPath: f.directory.recordPath(session.id))
        let supervisor = f.supervisor()
        await supervisor.bootstrap()
        #expect(supervisor.runnerInfo(session: session.id).state == .running)
        #expect(runner.frames("shutdown").isEmpty)
        #expect(f.world.read { $0.launches.isEmpty })
    }

    // MARK: - Stop

    @Test("stop: the runner shuts down, its files go, and the next start gets a new runner")
    func stopThenStart() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        let first = try await supervisor.start(session: session.id)
        try await supervisor.stop(session: session.id, reason: "stopped")
        let runner = try #require(f.world.read { $0.runners.first })
        #expect(runner.frames("shutdown").first?["when"]?.stringValue == "now")
        #expect(runner.snapshot { $0.exited })
        #expect(!exists(f.directory.recordPath(session.id)))
        #expect(supervisor.runnerInfo(session: session.id).state == .stopped)
        #expect(await f.storedTypes(session.id).last == "session.ended")
        #expect(f.world.read { $0.signals.isEmpty })

        let second = try await supervisor.start(session: session.id)
        #expect(second.runnerID != first.runnerID)
        #expect(f.world.read { $0.launches.count } == 2)
    }

    /// crow#1686: a session switched from the terminal resumes a conversation
    /// the store has nothing of, so its runner reads the earlier turns back.
    @Test("start asks for the earlier turns only when it resumes a conversation the store has no item of")
    func importHistoryOnlyWhenResumingIntoAnEmptyStore() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let switched = f.sessions.add(conversation: "conv-switched")
        let fresh = f.sessions.add()
        let seen = f.sessions.add(conversation: "conv-seen")
        await f.sink.submit(AgentRuntimeStoredEvent(
            sessionID: seen.id, eventID: "old-runner:1", runnerID: "old-runner", runnerSeq: 1,
            event: f.event("item.upserted", ["item_id": .string("item:claude:a"), "kind": .string("user_message")])))
        let supervisor = f.supervisor()
        func startOptions(_ index: Int) -> [String: JSONValue]? {
            f.world.read { $0.runners }[index].frames("start").first?["options"]?.objectValue
        }

        _ = try await supervisor.start(session: switched.id)
        #expect(startOptions(0)?["resume"]?.stringValue == "conv-switched")
        #expect(startOptions(0)?["import_history"] == .bool(true))
        _ = try await supervisor.start(session: fresh.id)
        #expect(startOptions(1)?["resume"] == nil)
        #expect(startOptions(1)?["import_history"] == nil)
        _ = try await supervisor.start(session: seen.id)
        #expect(startOptions(2)?["resume"]?.stringValue == "conv-seen")
        #expect(startOptions(2)?["import_history"] == nil)

        // The import's items are stored: the next runner never reads them back again.
        let runner = try #require(f.world.read { $0.runners.first })
        runner.emit(f.event("item.upserted", ["item_id": .string("item:claude:b"), "kind": .string("user_message")]))
        #expect(await Self.eventually { await f.storedTypes(switched.id).contains("item.upserted") })
        try await supervisor.stop(session: switched.id, reason: "stopped")
        _ = try await supervisor.start(session: switched.id)
        #expect(startOptions(3)?["resume"]?.stringValue == "conv-switched")
        #expect(startOptions(3)?["import_history"] == nil)
    }

    /// crow#1874: a Codex session switched from the terminal reads its
    /// thread's earlier turns back too, under the same rule as Claude's.
    @Test("a Codex start asks for the earlier turns only when it resumes a thread the store has no item of")
    func codexImportHistoryOnlyWhenResumingIntoAnEmptyStore() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        let switched = f.sessions.add(agent: .codex, conversation: "thread-switched")
        let fresh = f.sessions.add(agent: .codex)
        let seen = f.sessions.add(agent: .codex, conversation: "thread-seen")
        await f.sink.submit(AgentRuntimeStoredEvent(
            sessionID: seen.id, eventID: "old-runner:1", runnerID: "old-runner", runnerSeq: 1,
            event: f.event("item.upserted", ["item_id": .string("item:codex:t:a"), "kind": .string("user_message")])))
        let supervisor = codexSupervisor(f, asks: HarnessAsks())
        func startOptions(_ index: Int) -> [String: JSONValue]? {
            f.world.read { $0.runners }[index].frames("start").first?["options"]?.objectValue
        }

        _ = try await supervisor.start(session: switched.id)
        #expect(startOptions(0)?["harness"]?.stringValue == "codex")
        #expect(startOptions(0)?["resume"]?.stringValue == "thread-switched")
        #expect(startOptions(0)?["import_history"] == .bool(true))
        _ = try await supervisor.start(session: fresh.id)
        #expect(startOptions(1)?["resume"] == nil)
        #expect(startOptions(1)?["import_history"] == nil)
        _ = try await supervisor.start(session: seen.id)
        #expect(startOptions(2)?["resume"]?.stringValue == "thread-seen")
        #expect(startOptions(2)?["import_history"] == nil)
    }

    /// crow#1686: an imported turn arrives already over. It never reads as
    /// running, and the message queue never hears of it.
    @Test("imported turns leave the turn state and the message queue alone")
    func importedTurnsAreHistoryOnly() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(conversation: "conv-1")
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        func info() -> AgentRunnerInfo { supervisor.runnerInfo(session: session.id) }
        for status in ["completed", "failed"] {
            runner.emit(f.event("turn.started", [
                "turn_id": .string("turn:claude:\(status)"), "status": .string(status), "imported": .bool(true),
            ]))
            runner.emit(f.event("turn.completed", [
                "turn_id": .string("turn:claude:\(status)"), "status": .string(status), "imported": .bool(true),
                "failure": .object(["class": .string("usage_limit"), "message": .string("limit")]),
            ]))
        }
        #expect(await Self.eventually { await f.storedTypes(session.id).count == 4 })
        #expect(info().turnState != "running")
        #expect(info().usageLimit == nil)
        #expect(f.sessions.read { $0.turnsCompleted.isEmpty })

        // A live turn after them is followed as always.
        runner.emit(f.event("turn.started", ["turn_id": .string("turn:claude:live")]))
        #expect(await Self.eventually { info().turnState == "running" })
        runner.emit(f.event("turn.completed", ["turn_id": .string("turn:claude:live"), "status": .string("completed")]))
        #expect(await Self.eventually { f.sessions.read { $0.turnsCompleted.map(\.1) } == ["completed"] })
    }

    @Test("a runner that ignores shutdown is signalled: SIGTERM, then SIGKILL")
    func stopEscalates() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        f.world.configure = { runner in
            runner.ignoresSigterm = true
            runner.failing["shutdown"] = "busy"
        }
        let supervisor = f.supervisor(timing: Fixture.fast)
        _ = try await supervisor.start(session: session.id)
        try await supervisor.stop(session: session.id, reason: "stopped")
        #expect(f.world.read { $0.signals.map(\.signal) } == [SIGTERM, SIGKILL])
        #expect(!exists(f.directory.recordPath(session.id)))
        #expect(supervisor.runnerInfo(session: session.id).state == .stopped)
    }

    @Test("stop on a runner that never answers shutdown still kills it within the stop window")
    func stopDoesntWaitForAnUnansweredShutdown() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        f.world.configure = { runner in
            runner.ignoresSigterm = true
            runner.silent = ["shutdown"]
        }
        // A command timeout far past the stop window: stop must not wait on it.
        var timing = Fixture.fast
        timing.command = .seconds(30)
        let supervisor = f.supervisor(timing: timing)
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        let began = ContinuousClock.now
        try await supervisor.stop(session: session.id, reason: "stopped")
        let took = ContinuousClock.now - began
        #expect(took < .seconds(5), "stop took \(took)")
        #expect(await Self.eventually { runner.frames("shutdown").count == 1 })
        #expect(f.world.read { $0.signals.map(\.signal) } == [SIGTERM, SIGKILL])
        #expect(!exists(f.directory.recordPath(session.id)))
        #expect(supervisor.runnerInfo(session: session.id).state == .stopped)
    }

    @Test("a hung runner's claude is gone by the time stop returns: it gets the watcher's SIGTERM, then SIGKILL")
    func killedRunnersClaudeIsEnded() async throws {
        for stubborn in [true, false] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let session = f.sessions.add()
            f.world.configure = { runner in
                runner.ignoresSigterm = true
                runner.silent = ["shutdown"]
            }
            let supervisor = f.supervisor(timing: Fixture.fast)
            _ = try await supervisor.start(session: session.id)
            let runner = try #require(f.world.read { $0.runners.first })
            let claude = f.world.addClaude(to: runner, ignoresSigterm: stubborn)
            try await supervisor.stop(session: session.id, reason: "stopped")
            #expect(!f.world.isAlive(claude), "claude outlived stop (ignores SIGTERM: \(stubborn))")
            let claudeSignals = f.world.read { $0.signals.filter { $0.pid == claude }.map(\.signal) }
            // Only one that ignores the watcher's SIGTERM needs crowd's SIGKILL.
            #expect(claudeSignals == (stubborn ? [SIGKILL] : []))
            #expect(f.world.read { $0.signals.filter { $0.pid == runner.pid }.map(\.signal) } == [SIGTERM, SIGKILL])
        }
    }

    // MARK: - Commands

    @Test("crowd follows the turn and open requests from the runtime events, and ignores the chat vocabulary")
    func turnAndRequestsFromRuntimeEvents() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        func info() -> AgentRunnerInfo { supervisor.runnerInfo(session: session.id) }
        runner.emit(f.event("turn.started", ["turn_id": .string("turn:claude:a")]))
        #expect(await Self.eventually { info().turnState == "running" })
        runner.emit(f.event("request.opened", ["request_id": .string("request:claude:t1")]))
        #expect(await Self.eventually { info().pendingRequests == ["request:claude:t1"] })
        runner.emit(f.event("request.resolved", ["request_id": .string("request:claude:t1"), "status": .string("cancelled")]))
        runner.emit(f.event("turn.completed", ["turn_id": .string("turn:claude:a"), "status": .string("interrupted")]))
        #expect(await Self.eventually { info().turnState == "interrupted" && info().pendingRequests.isEmpty })
        runner.emit(f.event("turn.started", ["turn_id": .string("turn:claude:b")]))
        runner.emit(f.event("turn.completed", ["turn_id": .string("turn:claude:b"), "status": .string("completed")]))
        #expect(await Self.eventually { info().turnState == "idle" })
        // The chat spike's flat events start nothing.
        runner.emit(.object(["kind": .string("user"), "text": .string("hi")]))
        runner.emit(f.event("notice", ["level": .string("info"), "code": .string("marker"), "text": .string("m")]))
        #expect(await Self.eventually { await f.storedTypes(session.id).contains("notice") })
        #expect(info().turnState == "idle")
    }

    @Test("crowd keeps the usage limit the runner reports, and clears it when a turn completes or nothing is rejected (crow#1623)")
    func usageLimitFromRuntimeEvents() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        func limit() -> AgentUsageLimit? { supervisor.runnerInfo(session: session.id).usageLimit }

        // The runner's notice, with the window's reset.
        runner.emit(f.event("notice", [
            "level": .string("warning"), "code": .string("usage_limit"),
            "text": .string("Usage limit reached. It resets at 05:00 UTC."),
            "data": .object(["window": .string("five_hour"), "resets_at": .string("2030-01-01T05:00:00.000Z")]),
        ]))
        #expect(await Self.eventually { limit() != nil })
        #expect(limit()?.source == .runtime)
        #expect(limit()?.resetsAt == AgentRuntimeSupervisor.date(iso: "2030-01-01T05:00:00Z"))
        #expect(limit()?.message == "Usage limit reached. It resets at 05:00 UTC.")
        #expect(supervisor.runnerInfo(session: session.id).json.objectValue?["usage_limit"] != .null)

        // A rate-limit update with nothing rejected: lifted.
        runner.emit(f.event("usage.updated", [
            "rate_limits": .array([.object(["window": .string("five_hour"), "status": .string("allowed")])]),
            "rate_limits_available": .bool(true),
        ]))
        #expect(await Self.eventually { limit() == nil })

        // A turn that failed at the limit records it, with its reset.
        runner.emit(f.event("turn.started", ["turn_id": .string("turn:claude:a")]))
        runner.emit(f.event("turn.completed", [
            "turn_id": .string("turn:claude:a"), "status": .string("failed"),
            "failure": .object([
                "class": .string("usage_limit"), "message": .string("Claude usage limit reached."),
                "reset_at": .string("2030-01-01T06:00:00Z"),
            ]),
        ]))
        #expect(await Self.eventually { limit()?.turnID == "turn:claude:a" })
        #expect(limit()?.resetsAt == AgentRuntimeSupervisor.date(iso: "2030-01-01T06:00:00Z"))
        // Another failure class leaves it; a rejected window keeps it.
        runner.emit(f.event("usage.updated", [
            "rate_limits": .array([.object(["window": .string("five_hour"), "status": .string("rejected")])]),
        ]))
        runner.emit(f.event("turn.completed", [
            "turn_id": .string("turn:claude:b"), "status": .string("failed"),
            "failure": .object(["class": .string("provider_error"), "message": .string("overloaded")]),
        ]))
        runner.emit(f.event("turn.completed", ["turn_id": .string("turn:claude:c"), "status": .string("interrupted")]))
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).turnState == "interrupted" })
        #expect(limit() != nil)
        // A turn that completes proves there is none.
        runner.emit(f.event("turn.completed", ["turn_id": .string("turn:claude:d"), "status": .string("completed")]))
        #expect(await Self.eventually { limit() == nil })
    }

    @Test("each usage-limit report renews the limit: past its first 15 minutes, and after a stale reset (crow#1623)")
    func usageLimitRenewedByEachReport() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let clock = Clock()
        let supervisor = f.supervisor(now: { clock.now })
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        let t0 = clock.now
        func info() -> AgentRunnerInfo { supervisor.runnerInfo(session: session.id) }
        func minutes(_ m: Double) -> Date { t0.addingTimeInterval(m * 60) }
        let iso = ISO8601DateFormatter()
        func notice() -> JSONValue {
            f.event("notice", ["level": .string("warning"), "code": .string("usage_limit"), "text": .string("Usage limit reached.")])
        }

        // No reset time, reported at 0 and again at 14 min.
        runner.emit(notice())
        #expect(await Self.eventually { info().usageLimitReportedAt == t0 })
        clock.advance(14 * 60)
        runner.emit(notice())
        #expect(await Self.eventually { info().usageLimitReportedAt == minutes(14) })
        #expect(info().usageLimit?.detectedAt == t0, "it began at the first report")
        #expect(info().usageLimitInForce(at: minutes(20)) != nil, "renewed past the first 15 minutes")
        #expect(info().usageLimitInForce(at: minutes(29)) == nil)

        // A failed turn with a reset at 25 min, then, after it passed, one with none.
        runner.emit(f.event("turn.completed", [
            "turn_id": .string("turn:claude:a"), "status": .string("failed"),
            "failure": .object(["class": .string("usage_limit"), "reset_at": .string(iso.string(from: minutes(25)))]),
        ]))
        #expect(await Self.eventually { info().usageLimit?.turnID == "turn:claude:a" })
        clock.advance(16 * 60) // 30 min
        #expect(info().usageLimitInForce(at: clock.now) == nil, "the reset passed with no new report")
        runner.emit(f.event("turn.completed", [
            "turn_id": .string("turn:claude:b"), "status": .string("failed"),
            "failure": .object(["class": .string("usage_limit"), "message": .string("Still limited.")]),
        ]))
        #expect(await Self.eventually { info().usageLimit?.turnID == "turn:claude:b" })
        #expect(info().usageLimit?.resetsAt == minutes(25), "the stale reset is kept, not trusted")
        #expect(info().usageLimitInForce(at: minutes(31)) != nil, "still limited after the old reset")
        #expect(info().usageLimitInForce(at: minutes(45)) == nil)

        // A completed turn clears both.
        runner.emit(f.event("turn.completed", ["turn_id": .string("turn:claude:c"), "status": .string("completed")]))
        #expect(await Self.eventually { info().usageLimit == nil })
        #expect(info().usageLimitReportedAt == nil)
    }

    @Test("commands reach the runner with their ids; a refusal comes back as an error")
    func commandsRoute() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        f.world.configure = { $0.failing["interrupt"] = "nothing to interrupt" }
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let messageID = UUID()
        try await supervisor.send(session: session.id, content: [.text("hi"), .image(mediaType: "image/png", base64: "AAAA")],
                                  commandID: messageID, mode: .queue)
        try await supervisor.respond(
            session: session.id, requestID: "r1",
            response: AgentRuntimeResponse(decision: .decline, feedback: "no", answers: ["q1": ["Red", "Blue"]]),
            commandID: "p1")
        try await supervisor.forceStop(session: session.id, commandID: "f1")
        try await supervisor.setOptions(session: session.id, options: AgentRuntimeOptionsChange(permissionMode: "acceptEdits"), commandID: "o1")
        await #expect(throws: AgentRuntimeError.runnerFailed("nothing to interrupt")) {
            try await supervisor.interrupt(session: session.id, commandID: "i1")
        }
        await #expect(throws: AgentRuntimeError.self) {
            try await supervisor.setOptions(session: session.id, options: AgentRuntimeOptionsChange(permissionMode: "bypassPermissions"), commandID: "o2")
        }

        let runner = try #require(f.world.read { $0.runners.first })
        let message = try #require(runner.frames("message").first)
        // The message's id is its id in the conversation, as the contract writes uuids.
        #expect(message["command_id"]?.stringValue == messageID.uuidString.lowercased())
        #expect(message["mode"]?.stringValue == "queue")
        #expect(message["content"]?.arrayValue?.count == 2)
        #expect(message["content"]?.arrayValue?.last?.objectValue?["source"]?.objectValue?["media_type"]?.stringValue == "image/png")
        let respond = try #require(runner.frames("respond").first)
        #expect(respond["request_id"]?.stringValue == "r1")
        #expect(respond["decision"]?.stringValue == "decline")
        #expect(respond["feedback"]?.stringValue == "no")
        #expect(respond["answers"] == .object(["q1": .array([.string("Red"), .string("Blue")])]))
        #expect(respond["behavior"] == nil)
        #expect(runner.frames("force_stop").first?["command_id"]?.stringValue == "f1")
        #expect(runner.frames("set_options").first?["options"]?.objectValue?["permission_mode"]?.stringValue == "acceptEdits")
        #expect(f.sessions.read { $0.modes[session.id] } == "acceptEdits")
        #expect(runner.frames("set_options").count == 1)
    }

    @Test("stop_task carries a task id or all, its answer comes back per task, and an older runner is named (crow#1697)")
    func stopTaskRoutes() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })

        runner.answers["stop_task"] = ["task_id": .string("b1"), "stopped": .bool(true), "status": .string("stopped")]
        let one = try await supervisor.stopTask(session: session.id, taskID: "b1", commandID: "st-1")
        #expect(one == [AgentTaskStopOutcome(taskID: "b1", stopped: true, status: "stopped")])

        runner.answers["stop_task"] = [
            "all": .bool(true), "stopped": .bool(false),
            "tasks": .array([
                .object(["task_id": .string("b2"), "stopped": .bool(true), "status": .string("stopped")]),
                .object(["task_id": .string("a1"), "stopped": .bool(false), "reason": .string("timeout")]),
            ]),
        ]
        let all = try await supervisor.stopTask(session: session.id, taskID: nil, commandID: "st-2")
        #expect(all == [
            AgentTaskStopOutcome(taskID: "b2", stopped: true, status: "stopped"),
            AgentTaskStopOutcome(taskID: "a1", stopped: false, reason: "timeout"),
        ])

        let frames = runner.frames("stop_task")
        #expect(frames.map { $0["command_id"]?.stringValue } == ["st-1", "st-2"])
        #expect(frames.map { $0["task_id"]?.stringValue } == ["b1", nil])
        #expect(frames.map { $0["all"]?.boolValue } == [nil, true])

        // A runner from before crow#1697 doesn't know the command: crowd says so.
        runner.failing["stop_task"] = "unknown command stop_task"
        do {
            _ = try await supervisor.stopTask(session: session.id, taskID: "b1", commandID: "st-3")
            Issue.record("an older runner's refusal should throw")
        } catch let AgentRuntimeError.refused(why) {
            #expect(why.contains("older than this Crow"))
        }
        // Any other refusal comes back as the runner said it.
        runner.failing["stop_task"] = "the runner has not been started"
        await #expect(throws: AgentRuntimeError.runnerFailed("the runner has not been started")) {
            _ = try await supervisor.stopTask(session: session.id, taskID: "b1", commandID: "st-4")
        }
    }

    // MARK: - Composer (crow#1631)

    @Test("a Stop's phase follows the clock: stopping, closing at 10 s, unresponsive at 20 s (crow#1631)")
    func stopEscalationTimings() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let clock = Clock()
        let supervisor = f.supervisor(now: { clock.now })
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        func stop() -> AgentStopState? { supervisor.runnerInfo(session: session.id).stop }

        runner.emit(f.event("turn.started", ["turn_id": .string("turn:claude:a")]))
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).turnState == "running" })
        try await supervisor.interrupt(session: session.id, commandID: "stop-1")
        let t0 = clock.now
        #expect(stop()?.requestedAt == t0)
        #expect(stop()?.phase(at: clock.now) == .stopping)
        clock.advance(9.9)
        #expect(stop()?.phase(at: clock.now) == .stopping)
        clock.advance(0.1)
        #expect(stop()?.phase(at: clock.now) == .closing)
        clock.advance(10)
        #expect(stop()?.phase(at: clock.now) == .unresponsive)
        // A second Stop keeps the first one's time.
        try await supervisor.interrupt(session: session.id, commandID: "stop-2")
        #expect(stop()?.requestedAt == t0)

        // The turn ends: the stop is over. Then the runner reports a new
        // one unresponsive before 20 s: unresponsive at once.
        runner.emit(f.event("turn.completed", ["turn_id": .string("turn:claude:a"), "status": .string("interrupted")]))
        #expect(await Self.eventually { stop() == nil })
        runner.emit(f.event("turn.started", ["turn_id": .string("turn:claude:b")]))
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).turnState == "running" })
        try await supervisor.interrupt(session: session.id, commandID: "stop-3")
        clock.advance(11)
        runner.emit(f.event("notice", [
            "level": .string("warning"), "code": .string("interrupt_unresponsive"),
            "text": .string("Claude Code isn't answering."),
        ]))
        #expect(await Self.eventually { stop()?.unresponsiveAt == clock.now })
        #expect(stop()?.phase(at: clock.now) == .unresponsive)
        #expect(supervisor.runnerInfo(session: session.id).json.objectValue?["stop"]?.objectValue?["phase"]
            == .string("unresponsive"))

        // A Stop crowd has no record of (it restarted since): the runner's
        // report still brings up Force stop while the turn runs.
        runner.emit(f.event("turn.completed", ["turn_id": .string("turn:claude:b"), "status": .string("interrupted")]))
        #expect(await Self.eventually { stop() == nil })
        runner.emit(f.event("notice", [
            "level": .string("warning"), "code": .string("interrupt_unresponsive"), "text": .string("late"),
        ]))
        runner.emit(f.event("turn.started", ["turn_id": .string("turn:claude:c")]))
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).turnState == "running" })
        #expect(stop() == nil, "with no turn running, a stale report is ignored")
        runner.emit(f.event("notice", [
            "level": .string("warning"), "code": .string("interrupt_unresponsive"), "text": .string("after a restart"),
        ]))
        #expect(await Self.eventually { stop()?.phase(at: clock.now) == .unresponsive })
    }

    final class TurnStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        var get: String? { lock.withLock { value } }
        func set(_ v: String?) { lock.withLock { value = v } }
    }

    @Test("Force stop shows force_stopping until the runner reports the turn interrupted (crow#1631)")
    func forceStopMarksTheTurnInterrupted() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        // The queue's hold must land before the board says the turn ended.
        let atHold = TurnStateBox()
        f.sessions.update { $0.onTurnCompleted = { id, _ in atHold.set(supervisor.runnerInfo(session: id).turnState) } }
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        func info() -> AgentRunnerInfo { supervisor.runnerInfo(session: session.id) }
        runner.emit(f.event("turn.started", ["turn_id": .string("turn:claude:a")]))
        #expect(await Self.eventually { info().turnState == "running" })
        try await supervisor.interrupt(session: session.id, commandID: "stop-1")
        try await supervisor.forceStop(session: session.id, commandID: "force-1")
        #expect(info().stop?.phase(at: Date()) == .forceStopping)
        #expect(info().stop?.forceRequestedAt != nil)
        #expect(runner.frames("force_stop").first?["command_id"]?.stringValue == "force-1")

        // The runner killed Claude Code and ended the turn as interrupted.
        runner.emit(f.event("turn.completed", ["turn_id": .string("turn:claude:a"), "status": .string("interrupted")]))
        #expect(await Self.eventually { info().turnState == "interrupted" && info().stop == nil })
        #expect(f.sessions.read { $0.turnsCompleted.map(\.1) } == ["interrupted"])
        #expect(atHold.get == "running", "held before the board moved")

        // An interrupt the runner answers idle tracks no stop.
        runner.answers["interrupt"] = ["idle": .bool(true)]
        try await supervisor.interrupt(session: session.id, commandID: "stop-2")
        #expect(info().stop == nil)
    }

    @Test("set_options answers when it applies and the mode in effect; model and effort are kept (crow#1631)")
    func setOptionsReceipt() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(model: "opus", effort: "high")
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        let options = try #require(runner.frames("start").first?["options"]?.objectValue)
        #expect(options["model"] == .string("opus"), "the session's model rides the start")
        #expect(options["effort"] == .string("high"))

        runner.answers["set_options"] = ["applied": .string("after_turn"), "permission_mode": .string("default")]
        let receipt = try await supervisor.setOptions(
            session: session.id,
            options: AgentRuntimeOptionsChange(permissionMode: "auto", model: "sonnet", effort: "max"),
            commandID: "o1")
        #expect(receipt == AgentOptionsReceipt(applied: .afterTurn, permissionMode: "default"))
        let sent = try #require(runner.frames("set_options").first?["options"]?.objectValue)
        #expect(sent == ["permission_mode": .string("auto"), "model": .string("sonnet"), "effort": .string("max")])
        #expect(f.sessions.read { $0.modes[session.id] } == "default", "the mode Claude Code reports is kept")
        #expect(f.sessions.read { $0.sessions[session.id]?.agentModel } == "sonnet")
        #expect(f.sessions.read { $0.sessions[session.id]?.agentEffort } == "max")
        await #expect(throws: AgentRuntimeError.self) {
            try await supervisor.setOptions(
                session: session.id, options: AgentRuntimeOptionsChange(effort: "huge"), commandID: "o2")
        }

        // A permission_mode notice from the runner is kept too.
        runner.emit(f.event("notice", [
            "level": .string("info"), "code": .string("permission_mode"), "text": .string("Permission mode is now Auto."),
            "data": .object(["permission_mode": .string("auto"), "previous": .string("default")]),
        ]))
        #expect(await Self.eventually { f.sessions.read { $0.modes[session.id] } == "auto" })
    }

    @Test("the model catalog is read from the runner once; other sessions may show it, not check against it (crow#1631)")
    func catalogFromRunner() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let other = f.sessions.add()
        let supervisor = f.supervisor()
        await #expect(throws: AgentRuntimeError.notRunning) { try await supervisor.catalog(session: session.id) }
        #expect(supervisor.cachedCatalog(session: other.id) == nil)
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        runner.answers["options"] = [
            "models": .array([
                .object([
                    "value": .string("opus"), "display_name": .string("Opus"), "description": .string("Most capable"),
                    "supported_effort_levels": .array([.string("low"), .string("high")]),
                    "supports_auto_mode": .bool(true), "resolved_model": .string("claude-opus-5-5"),
                ]),
                .object(["value": .string("haiku"), "display_name": .string("Haiku")]),
                .object(["display_name": .string("no id")]),
            ]),
            "model": .string("opus"), "effort": .null, "permission_mode": .string("plan"),
        ]
        let catalog = try await supervisor.catalog(session: session.id)
        #expect(catalog.models.map(\.value) == ["opus", "haiku"])
        #expect(catalog.models.first?.supportedEffortLevels == ["low", "high"])
        #expect(catalog.models.first?.supportsAutoMode == true)
        #expect(catalog.model("claude-opus-5-5")?.displayName == "Opus")
        #expect(catalog.models.last?.supportedEffortLevels == [])
        #expect(catalog.permissionMode == "plan")
        _ = try await supervisor.catalog(session: session.id)
        #expect(runner.frames("options").count == 1, "read once per runner")
        #expect(supervisor.cachedCatalog(session: session.id) == catalog)
        #expect(supervisor.cachedCatalog(session: other.id) == nil, "another workspace's Claude Code may offer other models")
        #expect(supervisor.latestCatalog(agent: .claudeCode) == catalog, "what other sessions show until theirs is read")
        // Only to sessions on the same agent: a Codex session never shows Claude Code's models (crow#1872).
        #expect(supervisor.latestCatalog(agent: .codex) == nil)
    }

    @Test("A reset goes to the runner as null and leaves the session none; the kept list follows (crow#1631)")
    func setOptionsReset() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(model: "opus", effort: "high")
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        runner.answers["options"] = [
            "models": .array([
                .object(["value": .string("default"), "display_name": .string("Default (recommended)")]),
                .object(["value": .string("opus"), "display_name": .string("Opus")]),
            ]),
            "model": .string("opus"), "effort": .string("high"), "permission_mode": .string("default"),
        ]
        _ = try await supervisor.catalog(session: session.id)
        runner.answers["set_options"] = ["applied": .string("now")]
        _ = try await supervisor.setOptions(
            session: session.id, options: AgentRuntimeOptionsChange(model: "", effort: ""), commandID: "r1")
        let sent = try #require(runner.frames("set_options").last?["options"]?.objectValue)
        #expect(sent == ["model": .null, "effort": .null], "null: back to Claude Code's default")
        #expect(f.sessions.read { $0.sessions[session.id]?.agentModel } == nil)
        #expect(f.sessions.read { $0.sessions[session.id]?.agentEffort } == nil)
        #expect(supervisor.cachedCatalog(session: session.id)?.model == "default", "the list's own default row")
        #expect(supervisor.cachedCatalog(session: session.id)?.effort == nil)
        _ = try await supervisor.setOptions(
            session: session.id, options: AgentRuntimeOptionsChange(model: "opus"), commandID: "r2")
        #expect(try await supervisor.catalog(session: session.id).model == "opus", "the runner's copy follows too")
        #expect(runner.frames("options").count == 1, "still read once")
    }

    @Test("A refreshed catalog asks the runner again, and one read across a change isn't kept")
    func refreshedCatalog() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        let models: JSONValue = .array([
            .object(["value": .string("default"), "display_name": .string("Default (recommended)")]),
            .object(["value": .string("sonnet"), "display_name": .string("Sonnet")]),
        ])
        func answer(_ model: String, _ effort: String) {
            runner.answers["options"] = [
                "models": models, "model": .string(model), "effort": .string(effort),
                "permission_mode": .string("default"), "defaults": .bool(true),
            ]
        }
        answer("claude-opus-5-6", "high")
        #expect(try await supervisor.refreshedCatalog(session: session.id).reportsDefaults)
        answer("claude-opus-5-5", "xhigh")
        #expect(try await supervisor.refreshedCatalog(session: session.id).model == "claude-opus-5-5")
        #expect(supervisor.cachedCatalog(session: session.id)?.effort == "xhigh")
        #expect(runner.frames("options").count == 2)

        // Read before the change, answered after it.
        runner.silent = ["options"]
        let reading = Task { try await supervisor.refreshedCatalog(session: session.id) }
        #expect(await Self.eventually { runner.frames("options").count == 3 })
        runner.answers["set_options"] = ["applied": .string("now")]
        _ = try await supervisor.setOptions(
            session: session.id, options: AgentRuntimeOptionsChange(model: "sonnet"), commandID: "s1")
        let id = try #require(runner.frames("options").last?["command_id"]?.stringValue)
        runner.push([
            "type": .string("result"), "command_id": .string(id), "ok": .bool(true),
            "models": models, "model": .string("claude-opus-5-5"), "effort": .string("xhigh"), "defaults": .bool(true),
        ])
        #expect(try await reading.value.model == "sonnet")
        let kept = supervisor.cachedCatalog(session: session.id)
        #expect(kept?.model == "sonnet")
        #expect(kept?.effort == nil, "the old model's default effort isn't the new one's")
    }

    @Test("Claude Code starting has its models read, once; nothing else reads them unasked (crow#1631)")
    func catalogReadWhenClaudeStarts() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        runner.answers["options"] = [
            "models": .array([.object(["value": .string("opus"), "display_name": .string("Opus")])]),
            "model": .string("claude-opus-5-5"), "effort": .null, "permission_mode": .string("default"),
        ]
        #expect(runner.frames("options").isEmpty, "a start alone reads nothing")
        runner.emit(f.event("session.started", ["conversation_id": .string("conv-1"), "model": .string("claude-opus-5-5")]))
        #expect(await Self.eventually { supervisor.cachedCatalog(session: session.id) != nil })
        #expect(supervisor.cachedCatalog(session: session.id)?.models.map(\.value) == ["opus"])
        // Claude Code starts again (after a Force stop): the list is known.
        runner.emit(f.event("session.started", ["conversation_id": .string("conv-1"), "model": .string("claude-opus-5-5")]))
        runner.emit(f.event("usage.updated", ["context": .object(["used_tokens": .int(1)])]))
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).context?.usedTokens == 1 })
        #expect(runner.frames("options").count == 1)
    }

    @Test("context use and the model come from the runner's events; a message's attachments ride its frame (crow#1631)")
    func contextModelAndAttachments() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        func info() -> AgentRunnerInfo { supervisor.runnerInfo(session: session.id) }
        runner.emit(f.event("session.started", ["conversation_id": .string("conv-1"), "model": .string("claude-opus-5-5")]))
        runner.emit(f.event("usage.updated", [
            "context": .object(["used_tokens": .int(84_000), "window_tokens": .int(1_000_000)]),
        ]))
        #expect(await Self.eventually { info().context == AgentContextUsage(usedTokens: 84_000, windowTokens: 1_000_000) })
        #expect(info().model == "claude-opus-5-5")
        // A later report without the window keeps the one known.
        runner.emit(f.event("usage.updated", ["context": .object(["used_tokens": .int(90_000)])]))
        #expect(await Self.eventually { info().context?.usedTokens == 90_000 })
        #expect(info().context?.windowTokens == 1_000_000)

        try await supervisor.send(
            session: session.id, content: [.text("look")],
            attachments: [AgentRuntimeAttachment(path: "/tmp/a/shot.png", name: "shot.png")],
            commandID: UUID(), mode: .start)
        let message = try #require(runner.frames("message").first)
        #expect(message["content"] == .string("look"), "one text block goes as text: the runner adds the file list to it")
        #expect(message["attachments"] == .array([.object(["path": .string("/tmp/a/shot.png"), "name": .string("shot.png")])]))
    }

    @Test("commands to a session with no runner fail as not running; setOptions still keeps the mode")
    func commandsWithoutRunner() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        await #expect(throws: AgentRuntimeError.notRunning) {
            try await supervisor.send(session: session.id, content: [.text("hi")], commandID: UUID(), mode: .start)
        }
        try await supervisor.setOptions(session: session.id, options: AgentRuntimeOptionsChange(permissionMode: "auto"), commandID: "o1")
        #expect(f.sessions.read { $0.modes[session.id] } == "auto")
        #expect(await supervisor.status(session: session.id) == .stopped)
    }

    // MARK: - Crash loop

    @Test("three unexpected exits in ten minutes: back to terminal, a notice, a notification, stopped")
    func crashLoopFallsBack() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        f.world.configure = { $0.crashAfterStart = 1 << 8 }
        let supervisor = f.supervisor()
        for round in 1...3 {
            _ = try? await supervisor.start(session: session.id)
            #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .stopped }, "round \(round)")
            #expect(await Self.eventually { await f.storedTypes(session.id).filter { $0 == "session.ended" }.count == round })
        }
        #expect(await Self.eventually { f.sessions.read { $0.fallbacks } == [session.id] })
        #expect(await Self.eventually { f.sessions.read { $0.notifications.count } == 1 })
        let notice = await f.stored(session.id).last { $0.event.objectValue?["type"]?.stringValue == "notice" }
        #expect(notice?.event.objectValue?["payload"]?.objectValue?["code"]?.stringValue == "runtime_fallback")
        #expect(await f.stored(session.id).filter {
            $0.event.objectValue?["payload"]?.objectValue?["reason"]?.stringValue == "crashed"
        }.count == 3)
        await #expect(throws: AgentRuntimeError.self) { _ = try await supervisor.start(session: session.id) }
        #expect(f.world.read { $0.launches.count } == 3)
    }

    /// A review whose clone can't be made safe stays on the SDK when its
    /// runner crash-loops (crow#1635): the notice and the notification say
    /// so, instead of claiming the move.
    @Test("a crash loop that can't move the session says it stayed on the SDK")
    func crashLoopThatCantMoveSaysSo() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(kind: .review)
        f.sessions.update {
            $0.startOptions[session.id] = ["setting_sources": .array([.string("user")])]
            $0.fallbackStays = "Crow couldn't make this review's clone safe for a terminal agent."
        }
        f.world.configure = { $0.crashAfterStart = 1 << 8 }
        let supervisor = f.supervisor()
        for round in 1...3 {
            _ = try? await supervisor.start(session: session.id)
            #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .stopped }, "round \(round)")
            #expect(await Self.eventually { await f.storedTypes(session.id).filter { $0 == "session.ended" }.count == round })
        }
        #expect(await Self.eventually { f.sessions.read { $0.notifications.count } == 1 })
        let body = try #require(f.sessions.read { $0.notifications.first?.1 })
        #expect(body.contains("couldn't make this review's clone safe"))
        #expect(!body.contains("moved this session back"))
        #expect(f.sessions.read { $0.sessions[session.id]?.agentRuntime } == .sdk)
    }

    /// Restart recovery (crow#1625) hears of each exit crowd didn't ask for,
    /// after it counted toward the fallback: on the third, the session is
    /// already back on the terminal, so recovery never starts it again. A
    /// stop crowd asked for is not reported.
    @Test("an unexpected exit is reported after the crash-loop accounting; a requested stop is not")
    func unexpectedExitIsReportedAfterAccounting() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        final class Heard: @unchecked Sendable {
            private let lock = NSLock()
            private var calls: [(session: UUID, fellBack: Bool)] = []
            func add(_ id: UUID, _ fellBack: Bool) { lock.withLock { calls.append((id, fellBack)) } }
            var all: [(session: UUID, fellBack: Bool)] { lock.withLock { calls } }
        }
        let heard = Heard()
        let stopped = f.sessions.add()
        let supervisor = f.supervisor()
        let sessions = f.sessions
        await supervisor.onUnexpectedExit { id in heard.add(id, sessions.read { $0.fallbacks.contains(id) }) }

        _ = try await supervisor.start(session: stopped.id)
        try await supervisor.stop(session: stopped.id, reason: "test")
        #expect(await Self.eventually { supervisor.runnerInfo(session: stopped.id).state == .stopped })

        let crashing = f.sessions.add()
        f.world.configure = { $0.crashAfterStart = 1 << 8 }
        for round in 1...3 {
            _ = try? await supervisor.start(session: crashing.id)
            #expect(await Self.eventually { heard.all.count == round }, "round \(round)")
        }
        #expect(heard.all.map(\.session) == [crashing.id, crashing.id, crashing.id])
        #expect(heard.all.map(\.fellBack) == [false, false, true])
        #expect(f.sessions.read { $0.sessions[crashing.id]?.agentCrashStoppedAt } == nil, "it is on the terminal")
    }

    /// crow#2037 review: the supervisor and restart recovery together, wired
    /// as crowd wires them. A session the fallback leaves on the SDK (an
    /// OpenCode one, a review whose clone can't be made safe) crashes in a
    /// turn each time its runner starts. Recovery brings it back twice; the
    /// third crash stops it, and only a start from outside runs it again.
    @Test("a crash loop that leaves the session on the SDK ends: recovery doesn't start it again", arguments: [
        (AgentKind.openCode, SessionKind.work, TimeInterval(1)), (.openCode, .work, 200), (.claudeCode, .review, 1),
        (.grok, .work, 1), (.antigravity, .work, 1),
    ])
    func crashLoopOnTheSDKEnds(agent: AgentKind, kind: SessionKind, apart: TimeInterval) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let clock = Clock()
        let session = f.sessions.add(kind: kind, agent: agent, conversation: "conv-1")
        f.sessions.update {
            $0.fallbackStays = "It stays on the SDK runtime, stopped."
            if kind == .review { $0.startOptions[session.id] = ["setting_sources": .array([.string("user")])] }
        }
        f.world.configure = { [f] runner in
            clock.advance(apart)
            runner.harnesses = ["claude", "codex", "opencode", "grok", "antigravity"]
            runner.crashAfterStart = 1 << 8
            runner.emit(f.event("turn.started", ["turn_id": .string("turn:\(runner.runnerID)"), "status": .string("running")]))
        }
        var tools = f.tools
        if agent == .openCode {
            tools.binaryPath = "/fake/opencode"
            tools.binaryVersion = "2.6.7"
            tools.harness = .opencode
        }
        if agent == .grok {
            tools.binaryPath = "/fake/grok"
            tools.binaryVersion = "2.0.31"
            tools.harness = .grok
        }
        if agent == .antigravity {
            tools.binaryPath = "/fake/antigravity"
            tools.binaryVersion = "1.6.5"
            tools.harness = .antigravity
        }
        let store = try AgentEventStore.inMemory(now: { clock.now })
        let supervisor = f.supervisor(
            tools: .success(tools), sink: StoreAgentRuntimeEventSink(store: store, now: { clock.now }, publish: { _, _ in }),
            now: { clock.now })
        let sessions = f.sessions
        let recovery = AgentRuntimeRecovery(
            store: store, runtime: supervisor,
            environment: .init(
                session: { id in sessions.read { $0.sessions[id] } }, flagEnabled: { true },
                continueAfterRestart: { true }, now: { clock.now }))
        await supervisor.onUnexpectedExit { await recovery.runnerExited(session: $0) }
        func notices(_ code: String) async -> [AgentRuntimeNotice] {
            let events = (try? await store.events(session: session.id, after: 0, limit: 10_000).events) ?? []
            return events.compactMap { if case .notice(let n) = $0.body, n.code == code { n } else { nil } }
        }

        _ = try? await supervisor.start(session: session.id)
        #expect(await Self.eventually(.seconds(20)) { await notices("runtime_fallback").count == 1 })
        // Recovery's pass for the third crash ends in this notice.
        #expect(await Self.eventually(.seconds(20)) {
            await notices(AgentRuntimeRecoveryPolicy.NoticeCode.stopped).last?.turnID
                == f.world.read { $0.runners.last.map { "turn:\($0.runnerID)" } }
        })
        try await Task.sleep(for: .milliseconds(200))
        #expect(f.world.read { $0.launches.count } == 3, "the first start and two recoveries")
        #expect(supervisor.runnerInfo(session: session.id).state == .stopped)
        #expect(f.sessions.read { $0.sessions[session.id]?.agentRuntime } == .sdk)
        #expect(f.sessions.read { $0.notifications.count } == 1)
        #expect(f.sessions.read { $0.sessions[session.id]?.isAgentCrashStopped } == true, "Crow's messages wait on this")

        // The operator's message starts it, on the same conversation.
        f.world.configure = { $0.harnesses = ["claude", "codex", "opencode", "grok", "antigravity"] }
        #expect(try await supervisor.start(session: session.id).state == .running)
        #expect(f.world.read { $0.runners.last }?.frames("start").first?["options"]?.objectValue?["resume"] == .string("conv-1"))
        #expect(f.sessions.read { $0.sessions[session.id]?.agentCrashStoppedAt } == nil, "it runs: Crow's messages go again")
    }

    /// A parked session's runner starts for any message (crow#1818). One that
    /// couldn't start three times is stopped, not parked.
    @Test("a parked session the crash limit stopped is no longer parked, and is marked as stopped")
    func crashLoopEndsThePark() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(conversation: "conv-1")
        f.sessions.update {
            $0.sessions[session.id]?.agentParkedAt = Date(timeIntervalSince1970: 1_800_000_000)
            $0.fallbackStays = "It stays on the SDK runtime, stopped."
        }
        let supervisor = f.supervisor()
        await supervisor.noteFailure(session.id, "one")
        await supervisor.noteFailure(session.id, "two")
        #expect(f.sessions.read { $0.sessions[session.id]?.isAgentCrashStopped } == false)
        #expect(f.sessions.read { $0.sessions[session.id]?.agentParkedAt } != nil)
        await supervisor.noteFailure(session.id, "three")
        #expect(f.sessions.read { $0.sessions[session.id]?.agentParkedAt } == nil)
        #expect(f.sessions.read { $0.sessions[session.id]?.isAgentCrashStopped } == true)
    }

    @Test("three Claude Code start failures fall back too, and the runner is stopped")
    func claudeStartFailuresFallBack() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        for _ in 1...3 {
            runner.emit(f.event("notice", [
                "level": .string("error"), "code": .string("claude_start_failed"), "text": .string("exited 1"),
            ]))
        }
        #expect(await Self.eventually { f.sessions.read { $0.fallbacks } == [session.id] })
        #expect(await Self.eventually { runner.snapshot { $0.exited } })
        #expect(await Self.eventually { supervisor.runnerInfo(session: session.id).state == .stopped })
        #expect(!exists(f.directory.recordPath(session.id)))
    }

    /// crow#1624: the terminal that takes the conversation over must never
    /// run beside the runner, so the runner is gone before the fallback
    /// reaches crowd's terminal half.
    @Test("the fallback stops the runner before the terminal takes the conversation")
    func fallbackStopsTheRunnerFirst() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var value: (exited: Bool, state: AgentRunnerState)?
        }
        let seen = Seen()
        f.sessions.update { sessions in
            sessions.onFallback = { id in
                let exited = runner.snapshot { $0.exited }
                let state = supervisor.runnerInfo(session: id).state
                seen.lock.withLock { seen.value = (exited, state) }
            }
        }
        for _ in 1...3 {
            runner.emit(f.event("notice", [
                "level": .string("error"), "code": .string("claude_start_failed"), "text": .string("exited 1"),
            ]))
        }
        #expect(await Self.eventually { f.sessions.read { $0.fallbacks } == [session.id] })
        let atFallback = try #require(seen.lock.withLock { seen.value })
        #expect(atFallback.exited)
        #expect(atFallback.state == .stopped)
        // The notice is stored after the move: wait for it, not just the move
        // (it lost that race in 2 of 16 runs, crow#1875 review round 8).
        func notice() async -> String? {
            await f.stored(session.id).compactMap { $0.event.objectValue?["payload"]?.objectValue }
                .last { $0["code"]?.stringValue == "runtime_fallback" }?["text"]?.stringValue
        }
        #expect(await Self.eventually { await notice() != nil })
        #expect(await notice()?.contains("resumes the same conversation") == true)
    }

    @Test("a runner's visible changes are announced; the flag-off reconciler waits on them")
    func statusChangesAreAnnounced() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let supervisor = f.supervisor()
        _ = try await supervisor.start(session: session.id)
        #expect(await Self.eventually { f.sessions.read { $0.statusChanges }.contains(session.id) })
        let afterStart = f.sessions.read { $0.statusChanges.count }
        try await supervisor.stop(session: session.id, reason: "stopped")
        #expect(await Self.eventually { f.sessions.read { $0.statusChanges.count } > afterStart })
        #expect(f.sessions.read { $0.statusChanges }.allSatisfy { $0 == session.id })
    }

    @Test("two failures, then quiet past the window, don't fall back")
    func failuresOutsideTheWindowDontCount() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let clock = Clock()
        let supervisor = AgentRuntimeSupervisor(
            directory: f.directory, host: FakeHost(world: f.world), sink: f.sink, sessions: f.sessions.port,
            tools: { [tools = f.tools] _ in .success(tools) }, timing: Fixture.timing, crowdVersion: "test",
            log: { _ in }, now: { clock.now })
        await supervisor.noteFailure(session.id, "one")
        await supervisor.noteFailure(session.id, "two")
        clock.advance(601)
        await supervisor.noteFailure(session.id, "three")
        #expect(f.sessions.read { $0.fallbacks }.isEmpty)
        await supervisor.noteFailure(session.id, "four")
        #expect(f.sessions.read { $0.fallbacks }.isEmpty)
        await supervisor.noteFailure(session.id, "five")
        #expect(f.sessions.read { $0.fallbacks } == [session.id])
    }

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    // MARK: - Visible state

    @Test("agent_runner: the runner for an SDK session, null for a terminal one")
    func agentRunnerField() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let sdk = f.sessions.add()
        let terminal = f.sessions.add(runtime: .terminal)
        let supervisor = f.supervisor()
        #expect(AgentRunnerInfo.field(for: terminal, runtime: supervisor) == .null)
        #expect(AgentRunnerInfo.field(for: sdk, runtime: nil).objectValue?["state"]?.stringValue == "stopped")
        let info = try await supervisor.start(session: sdk.id)
        let field = try #require(AgentRunnerInfo.field(for: sdk, runtime: supervisor).objectValue)
        #expect(field["state"]?.stringValue == "running")
        #expect(field["pid"]?.intValue == info.pid.map(Int.init))
        #expect(field["runner_id"]?.stringValue == info.runnerID)
        #expect(field["connected"]?.boolValue == true)
        #expect(field["protocol"]?.intValue == 1)
        #expect(field["versions"]?.objectValue?["events"]?.stringValue == "1")
    }

    // MARK: - Files and processes

    @Test("records are created exclusively and round-trip")
    func recordsAreExclusive() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let id = UUID()
        let record = try f.record(id, pid: 12, startTime: 34)
        #expect(f.directory.readRecord(id) == record)
        #expect(throws: AgentRunnerFileError.recordExists(id)) { try f.directory.createRecord(record) }
        var updated = record
        updated.pid = 56
        try f.directory.replaceRecord(updated)
        #expect(f.directory.readRecord(id)?.pid == 56)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: f.directory.recordPath(id))[.posixPermissions] as? Int)
        #expect(mode == 0o600)
    }

    @Test("a byte stream is split into whole lines across chunks")
    func lineSplitter() {
        let s = AgentSDKLineSplitter()
        #expect(s.feed(Data("{\"a\":1}\n{\"b\"".utf8)) == ["{\"a\":1}"])
        #expect(s.feed(Data(":2}\n\n".utf8)) == ["{\"b\":2}"])
        #expect(s.pendingByteCount == 0)
        #expect(s.feed(Data("tail".utf8)).isEmpty)
        #expect(s.pendingByteCount == 4)
        #expect(s.flush() == "tail")
        #expect(s.flush() == nil)
    }

    @Test("journal parsing: acks, a newer line per seq, a torn last line")
    func journalParsing() {
        let text = """
        {"runner_seq":1,"event_id":"r:1","event":{"type":"a"}}
        {"runner_seq":2,"event_id":"r:2","event":{"type":"b"}}
        {"ack":1}
        {"runner_seq":2,"event_id":"r:2","event":{"type":"b2"}}
        {"runner_seq":3,"event_id":"r:3","event":{"type":"c"}}
        {"runner_seq":4,"event_id":"r:4","eve
        """
        let journal = AgentRunnerJournal.parse(Data(text.utf8))
        #expect(journal.acked == 1)
        #expect(journal.entries.map(\.runnerSeq) == [2, 3])
        #expect(journal.entries.first?.event.objectValue?["type"]?.stringValue == "b2")
    }

    @Test("this process is alive, with a stable start time")
    func processFacts() {
        let me = getpid()
        #expect(AgentRunnerProcesses.isAlive(me))
        let start = AgentRunnerProcesses.startTime(me)
        #expect(start != nil)
        #expect(AgentRunnerProcesses.startTime(me) == start)
        #expect(!AgentRunnerProcesses.isAlive(0))
    }

    @Test("the socket connection: line-delimited JSON both ways, close-on-exec, EOF ends the stream")
    func unixConnectionRoundTrip() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.directory.ensure()
        let path = f.directory.root.appendingPathComponent("t.sock").path
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(server >= 0)
        defer { close(server) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0)
        #expect(listen(server, 1) == 0)

        let connection = try UnixAgentRunnerConnection.connect(path)
        let client = accept(server, nil, nil)
        #expect(client >= 0)
        try connection.send(["type": .string("hello"), "ack_through": .int(3)])
        var line = Data()
        var byte: UInt8 = 0
        while read(client, &byte, 1) == 1, byte != 0x0A { line.append(byte) }
        let hello = try JSONDecoder().decode([String: JSONValue].self, from: line)
        #expect(hello["ack_through"]?.intValue == 3)

        let out = #"{"type":"welcome","runner_id":"r","protocol":1,"pid":5}"# + "\n" + #"{"type":"event","runner_seq":1}"# + "\n"
        _ = out.withCString { write(client, $0, strlen($0)) }
        var frames = connection.frames.makeAsyncIterator()
        #expect(await frames.next()?["type"]?.stringValue == "welcome")
        #expect(await frames.next()?["runner_seq"]?.intValue == 1)
        close(client)
        #expect(await frames.next() == nil)
        #expect(throws: (any Error).self) { try connection.send(["type": .string("ack")]) }
    }

    /// A child of this test process, by `posix_spawn`; in its own session
    /// when `setsid`. Nothing reaps it unless the test does.
    private static func spawnChild(_ argv: [String], setsid: Bool) throws -> pid_t {
        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        if setsid { posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSID)) }
        var pid: pid_t = 0
        var cArgs = argv.map { strdup($0) } + [nil]
        defer { for p in cArgs { free(p) } }
        let rc = posix_spawn(&pid, argv[0], nil, &attrs, &cArgs, environ)
        guard rc == 0 else { throw AgentRunnerHostError.spawn("posix_spawn: \(rc)") }
        return pid
    }

    @Test("a runner left from before a re-exec is still crowd's child: once it exits, isAlive reaps it and says so")
    func formerChildZombieIsReaped() async throws {
        let host = LiveAgentRunnerHost(findExecutable: { _ in nil }, log: { _ in })
        let pid = try Self.spawnChild(["/usr/bin/true"], setsid: true)
        // Exited, not reaped: a zombie that kill(pid, 0) still finds.
        try await Task.sleep(for: .milliseconds(200))
        #expect(kill(pid, 0) == 0)
        #expect(!host.isAlive(pid))
        #expect(kill(pid, 0) == -1 && errno == ESRCH, "reaped")

        // A live child is still alive.
        let sleeper = try Self.spawnChild(["/bin/sleep", "5"], setsid: true)
        #expect(host.isAlive(sleeper))
        kill(sleeper, SIGKILL)
        var status: Int32 = 0
        waitpid(sleeper, &status, 0)
    }

    @Test("childGroupLeaders lists the children that lead their own group, and only those")
    func childGroupLeadersFindsOwnGroupChildren() async throws {
        let leader = try Self.spawnChild(["/bin/sleep", "5"], setsid: true)
        let follower = try Self.spawnChild(["/bin/sleep", "5"], setsid: false)
        defer {
            for pid in [leader, follower] {
                kill(pid, SIGKILL)
                var status: Int32 = 0
                waitpid(pid, &status, 0)
            }
        }
        let found = AgentRunnerProcesses.childGroupLeaders(of: getpid())
        #expect(found.contains(leader))
        #expect(!found.contains(follower))
    }

    @Test("send returns at once when the runner stops reading; close ends the connection")
    func sendNeverBlocksOnAStalledPeer() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.directory.ensure()
        let path = f.directory.root.appendingPathComponent("w.sock").path
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(server) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(listen(server, 1) == 0)
        let connection = try UnixAgentRunnerConnection.connect(path)
        let client = accept(server, nil, nil)
        defer { close(client) }
        // 32 MiB to a peer that never reads: far past any socket buffer.
        let image = String(repeating: "A", count: 4 * 1024 * 1024)
        let began = ContinuousClock.now
        for i in 0..<8 {
            try connection.send(["type": .string("message"), "command_id": .string("m\(i)"), "data": .string(image)])
        }
        #expect(ContinuousClock.now - began < .seconds(2))
        connection.close()
        var frames = connection.frames.makeAsyncIterator()
        #expect(await frames.next() == nil)
        #expect(throws: (any Error).self) { try connection.send(["type": .string("ack")]) }
    }

    // MARK: - Parity

    private static var agentRuntimeDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("agent-runtime")
    }

    @Test("crowd's runner protocol range ends at the runner's RUNNER_PROTOCOL_VERSION")
    func runnerProtocolMatchesJS() throws {
        let source = try String(contentsOf: Self.agentRuntimeDir.appendingPathComponent("runner-core.mjs"), encoding: .utf8)
        let match = try #require(source.firstMatch(of: /export const RUNNER_PROTOCOL_VERSION = (\d+);/))
        #expect(Int(match.1) == AgentRuntimeSupervisor.runnerProtocols.upperBound)
    }

    /// crowd never offers a Codex the runner's client would refuse: its
    /// floor (ADR 0042) is at least the client's (crow#1872).
    @Test("crowd's Codex floor is at least the runner client's CODEX_VERSION_FLOOR")
    func codexFloorCoversTheClient() throws {
        let source = try String(
            contentsOf: Self.agentRuntimeDir.appendingPathComponent("codex-app-server.mjs"), encoding: .utf8)
        let match = try #require(source.firstMatch(of: /export const CODEX_VERSION_FLOOR = '(\d+\.\d+\.\d+)';/))
        let client = try #require(AgentRuntimeVersion(String(match.1)))
        #expect(client <= AgentRuntimeHost.codexMinimum)
    }

    /// The same for OpenCode (crow#2037): equal, as the two are one decision.
    @Test("crowd's OpenCode floor is the runner's OPENCODE_VERSION_FLOOR")
    func opencodeFloorIsTheRunners() throws {
        let source = try String(
            contentsOf: Self.agentRuntimeDir.appendingPathComponent("opencode-server.mjs"), encoding: .utf8)
        let match = try #require(source.firstMatch(of: /export const OPENCODE_VERSION_FLOOR = '(\d+\.\d+\.\d+)';/))
        #expect(AgentRuntimeVersion(String(match.1)) == AgentRuntimeHost.opencodeMinimum)
    }

    /// The same for Antigravity (crow#2044). Its runner's `start` can first
    /// wait for an earlier `agy`, then load the conversation, and crowd has to
    /// wait longer than both.
    @Test("crowd's Antigravity floor is the runner's ANTIGRAVITY_VERSION_FLOOR, and it waits longer than a start may take")
    func antigravityFloorAndStartWait() throws {
        func number(_ file: String, _ name: String) throws -> Int {
            let source = try String(contentsOf: Self.agentRuntimeDir.appendingPathComponent(file), encoding: .utf8)
            let match = try #require(source.firstMatch(of: try Regex("export const \(name) = ([0-9_]+);")))
            return try #require(Int(String(match[1].substring ?? "").filter { $0 != "_" }))
        }
        let versions = try String(
            contentsOf: Self.agentRuntimeDir.appendingPathComponent("antigravity-versions.mjs"), encoding: .utf8)
        let floor = try #require(versions.firstMatch(of: /export const ANTIGRAVITY_VERSION_FLOOR = '(\d+\.\d+\.\d+)';/))
        #expect(AgentRuntimeVersion(String(floor.1)) == AgentRuntimeHost.antigravityMinimum)

        let timing = AgentRuntimeSupervisor.Timing()
        let wait = try number("agent-owner.mjs", "OWNER_EXIT_WAIT_MS") + number("codex-bridge.mjs", "LOAD_TIMEOUT_MS")
        #expect(timing.antigravityStart > .milliseconds(wait))
        #expect(AgentRuntimeLaunch.limit(for: .antigravity) >= timing.startConnect + timing.antigravityStart)
        let probe = try number("antigravity-account.mjs", "ANTIGRAVITY_PROBE_TIMEOUT_MS")
        #expect(AgentRuntimeHost.antigravityAccountTimeout > .milliseconds(probe))
    }

    /// The same for Grok Build (crow#2042), one floor per major.
    @Test("crowd's Grok Build floors are the runner's GROK_VERSION_FLOORS, and it waits longer than Grok may take to load")
    func grokFloorsAreTheRunners() throws {
        let versions = try String(
            contentsOf: Self.agentRuntimeDir.appendingPathComponent("grok-versions.mjs"), encoding: .utf8)
        let list = try #require(versions.firstMatch(of: /export const GROK_VERSION_FLOORS = Object\.freeze\(\[([^\]]*)\]\);/))
        let floors = String(list.1).matches(of: /'(\d+\.\d+\.\d+)'/).compactMap { AgentRuntimeVersion(String($0.1)) }
        #expect(floors == AgentRuntimeHost.grokMinimums)

        let profile = try String(
            contentsOf: Self.agentRuntimeDir.appendingPathComponent("grok-profile.mjs"), encoding: .utf8)
        let load = try #require(profile.firstMatch(of: /export const GROK_LOAD_TIMEOUT_MS = ([\d_]+);/))
        let milliseconds = try #require(Int(load.1.filter { $0 != "_" }))
        let timing = AgentRuntimeSupervisor.Timing()
        #expect(timing.limit("start", harness: .grok) > .milliseconds(milliseconds + 5000))
        #expect(timing.limit("message", harness: .grok) == timing.command)
        #expect(timing.limit("start", harness: .claude) == timing.command)
        // `start-agent` waits longer than that again, and then its first message.
        #expect(AgentRuntimeLaunch.limit(for: .grok) >= timing.startConnect + timing.grokStart)
        #expect(AgentRuntimeLaunch.limit(for: .codex) == AgentRuntimeLaunch.limit)
    }

    @Test("the welcome's harnesses are read, and a runner older than crow#1868 names none")
    func welcomeHarnesses() throws {
        var frame: [String: JSONValue] = [
            "type": .string("welcome"), "runner_id": .string("R1"), "protocol": .int(1), "pid": .int(42),
        ]
        #expect(try #require(AgentRuntimeSupervisor.RunnerWelcome(frame)).harnesses == nil)
        frame["harnesses"] = .array([.string("claude"), .string("codex")])
        #expect(try #require(AgentRuntimeSupervisor.RunnerWelcome(frame)).harnesses == ["claude", "codex"])
    }

    // MARK: - Codex (crow#1872)

    /// A supervisor whose tools answer per harness, recording each ask.
    final class HarnessAsks: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [AgentRuntimeHarness] = []
        var asked: [AgentRuntimeHarness] { lock.withLock { _asked } }
        func add(_ harness: AgentRuntimeHarness) { lock.withLock { _asked.append(harness) } }
    }

    private func codexSupervisor(
        _ f: Fixture, asks: HarnessAsks = HarnessAsks(),
        codex: Result<AgentRuntimeSupervisor.Tools, AgentRuntimeError>? = nil,
        codexUsage: CodexUsageLedger? = nil
    ) -> AgentRuntimeSupervisor {
        var codexTools = f.tools
        codexTools.binaryPath = "/fake/codex"
        codexTools.binaryVersion = "codex-cli 0.171.0"
        codexTools.harness = .codex
        let codex = codex ?? .success(codexTools)
        return AgentRuntimeSupervisor(
            directory: f.directory, host: FakeHost(world: f.world), sink: f.sink, sessions: f.sessions.port,
            tools: { [claude = f.tools] harness in
                asks.add(harness)
                return harness == .claude ? .success(claude) : codex
            },
            timing: Fixture.timing, crowdVersion: "test", codexUsage: codexUsage, log: { _ in })
    }

    @Test("a Codex work session starts its runner with harness codex, its binary, its mode and its thread id")
    func codexStartOptions() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        let session = f.sessions.add(agent: .codex, conversation: "thread-1", model: "gpt-5.5", effort: "minimal")
        let gateway: JSONValue = .object(["provider": .string("crow-corveil"), "base_url": .string("https://gw.example/v1")])
        f.sessions.update {
            $0.startOptions[session.id] = [
                "gateway": gateway,
                "exclude_env": .array([.string("CROW_CORVEIL_GATEWAY_KEY")]),
                // crowd's own fields win over anything a port adds.
                "harness": .string("claude"), "binary": .string("/elsewhere/codex"),
            ]
        }
        let asks = HarnessAsks()
        let supervisor = codexSupervisor(f, asks: asks)

        let info = try await supervisor.start(session: session.id)
        #expect(info.state == .running)
        #expect(asks.asked == [.codex])

        let runner = try #require(f.world.read { $0.runners.first })
        let options = try #require(runner.frames("start").first?["options"]?.objectValue)
        #expect(options["harness"]?.stringValue == "codex")
        #expect(options["binary"]?.stringValue == "/fake/codex")
        #expect(options["cwd"]?.stringValue == f.sessions.worktree)
        // The session's Codex thread id, never `continue`.
        #expect(options["resume"]?.stringValue == "thread-1")
        #expect(options["continue"] == nil)
        // D12: a work session starts in plan mode, whatever its harness.
        #expect(options["permission_mode"]?.stringValue == "plan")
        #expect(options["model"]?.stringValue == "gpt-5.5")
        // An effort Codex takes and Claude Code doesn't.
        #expect(options["effort"]?.stringValue == "minimal")
        #expect(options["gateway"] == gateway)
        #expect(options["exclude_env"] == .array([.string("CROW_CORVEIL_GATEWAY_KEY")]))
        // A thread the store has nothing of (switched from the terminal,
        // crow#1874): the runner reads its earlier turns back from Codex.
        #expect(options["import_history"] == .bool(true))
        // Claude Code's own options stay off a Codex start.
        for key in ["claude", "prompt_suggestions", "additional_directories"] {
            #expect(options[key] == nil, "\(key)")
        }

        let record = try #require(f.directory.readRecord(session.id))
        #expect(record.codexVersion == "codex-cli 0.171.0")
        #expect(record.claudeVersion == nil)

        // The thread id session.started reports becomes the session's
        // conversation id, which the next start resumes.
        runner.emit(f.event("session.started", ["conversation_id": .string("thread-2"), "harness": .string("codex")]))
        #expect(await Self.eventually { f.sessions.read { $0.conversations[session.id] } == ["thread-2"] })
        #expect(f.sessions.read { $0.sessions[session.id]?.harnessConversationID } == "thread-2")
    }

    /// crow#1872 review: the reviewer's reproduction. A model and effort
    /// chosen for Codex stay behind when the session is handed to Claude
    /// Code, and the reverse: a start sends the harness its defaults instead.
    @Test("after a handoff, a start sends neither the model nor the effort chosen for the other harness")
    func handoffLeavesTheOptionsBehind() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        let codex = f.sessions.add(agent: .codex, model: "gpt-5.5", effort: "minimal")
        let claude = f.sessions.add(agent: .claudeCode, model: "opus", effort: "high")
        f.sessions.update {
            $0.sessions[codex.id]?.applyAgentKind(.claudeCode)
            $0.sessions[claude.id]?.applyAgentKind(.codex)
        }
        let supervisor = codexSupervisor(f)
        for (session, harness) in [(codex, "claude"), (claude, "codex")] {
            _ = try await supervisor.start(session: session.id)
            let runner = try #require(f.world.read { $0.runners.last })
            let options = try #require(runner.frames("start").first?["options"]?.objectValue)
            #expect(options["harness"]?.stringValue == harness)
            #expect(options["model"] == nil, "\(harness)")
            #expect(options["effort"] == nil, "\(harness)")
        }
    }

    @Test("a runner whose welcome doesn't list codex refuses a Codex session and is stopped before start")
    func codexRefusedByAnOlderRunner() async throws {
        for listed in [nil, ["claude"]] as [[String]?] {
            let f = try Fixture()
            defer { f.cleanUp() }
            f.world.configure = { $0.harnesses = listed }
            let session = f.sessions.add(agent: .codex)
            let supervisor = codexSupervisor(f)
            do {
                _ = try await supervisor.start(session: session.id)
                Issue.record("a runner without codex started a Codex session")
            } catch let AgentRuntimeError.refused(why) {
                #expect(why.contains("can't start codex (it runs claude)"))
                #expect(why.contains("make daemon"))
            }
            let runner = try #require(f.world.read { $0.runners.first })
            #expect(runner.frames("start").isEmpty)
            #expect(await Self.eventually { runner.snapshot { $0.exited } })
            #expect(supervisor.runnerInfo(session: session.id).state != .running)
        }
    }

    @Test("a Claude Code session still starts on a runner older than crow#1868")
    func claudeStartsOnARunnerWithoutHarnesses() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add()
        let asks = HarnessAsks()
        let supervisor = codexSupervisor(f, asks: asks)
        _ = try await supervisor.start(session: session.id)
        #expect(asks.asked == [.claude])
        let runner = try #require(f.world.read { $0.runners.first })
        #expect(runner.frames("start").first?["options"]?.objectValue?["claude"]?.stringValue == "/fake/claude")
    }

    @Test("a host without a usable Codex refuses a Codex session with the host's reason, before any runner")
    func codexRefusedWithoutCodex() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(agent: .codex)
        let supervisor = codexSupervisor(
            f, codex: .failure(.refused("The SDK runtime can't run Codex on this host: Codex 0.160.0 is older than 0.171.0.")))
        do {
            _ = try await supervisor.start(session: session.id)
            Issue.record("started without a usable Codex")
        } catch let AgentRuntimeError.refused(why) {
            #expect(why.contains("older than 0.171.0"))
        }
        #expect(f.world.read { $0.launches.isEmpty })
    }

    @Test("a harness the runtime doesn't run is refused")
    func otherHarnessesRefused() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let supervisor = codexSupervisor(f)
        let cases: [(Session, String)] = [
            (f.sessions.add(agent: .cursor), "Claude Code, Codex, OpenCode, Grok Build and Antigravity only"),
            (f.sessions.add(kind: .review, agent: .cursor), "Claude Code, Codex, OpenCode, Grok Build and Antigravity only"),
        ]
        for (session, expected) in cases {
            do {
                _ = try await supervisor.start(session: session.id)
                Issue.record("\(session.agentKind) \(session.kind) started")
            } catch let AgentRuntimeError.refused(why) {
                #expect(why.contains("can't start on the SDK runtime"))
                #expect(why.contains(expected), "\(why)")
            }
        }
        #expect(f.world.read { $0.launches.isEmpty })
    }

    // MARK: - Grok Build (crow#2042)

    private func grokSupervisor(
        _ f: Fixture, timing: AgentRuntimeSupervisor.Timing = Fixture.timing, harness: AgentRuntimeHarness = .grok
    ) -> AgentRuntimeSupervisor {
        var tools = f.tools
        tools.binaryPath = "/fake/\(harness.rawValue)"
        tools.binaryVersion = "2.0.31"
        tools.harness = harness
        return AgentRuntimeSupervisor(
            directory: f.directory, host: FakeHost(world: f.world), sink: f.sink, sessions: f.sessions.port,
            tools: { [tools] asked in
                asked == harness ? .success(tools) : .failure(.refused("asked for \(asked.rawValue)"))
            },
            timing: timing, crowdVersion: "test", log: { _ in })
    }

    @Test("a Grok Build work session starts its runner with harness grok, its binary, its mode and its session id")
    func grokStartOptions() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "grok"] }
        let session = f.sessions.add(agent: .grok, conversation: "g-1", model: "grok-4.7", effort: "high")
        let gateway: JSONValue = .object(["base_url": .string("https://gw.example/v1")])
        f.sessions.update { $0.startOptions[session.id] = ["gateway": gateway, "binary": .string("/elsewhere")] }
        _ = try await grokSupervisor(f).start(session: session.id)

        let options = try #require(starts(f).first)
        // Every option, so one the runner refuses (Claude Code's, a review's
        // or OpenCode's) would show here.
        #expect(Set(options.keys) == [
            "cwd", "harness", "binary", "permission_mode", "resume", "model", "effort", "import_history", "gateway",
        ])
        #expect(options["harness"] == .string("grok") && options["binary"] == .string("/fake/grok"))
        #expect(options["resume"] == .string("g-1") && options["permission_mode"] == .string("plan"))
        #expect(options["model"] == .string("grok-4.7") && options["effort"] == .string("high"))
        #expect(options["gateway"] == gateway)
        let record = try #require(f.directory.readRecord(session.id))
        #expect(record.grokVersion == "2.0.31" && record.harness == "grok")
        #expect(record.claudeVersion == nil && record.opencodeVersion == nil)
        #expect(AgentRuntimeSupervisor.harness(of: record) == .grok)
    }

    @Test("the gateway's key goes to a relaying runner on stdin; Codex, whose own process holds it, is started with it")
    func gatewayKeyStaysOutOfTheEnvironment() async throws {
        let name = "CROW_CORVEIL_GATEWAY_KEY"
        for (agent, harness) in [(AgentKind.grok, AgentRuntimeHarness.grok), (.openCode, .opencode), (.codex, .codex)] {
            let f = try Fixture()
            defer { f.cleanUp() }
            f.world.configure = { $0.harnesses = ["claude", "codex", "opencode", "grok"] }
            f.sessions.update { $0.env[name] = "sk-citadel-TESTTESTTEST" }
            let session = f.sessions.add(agent: agent)
            _ = try await grokSupervisor(f, harness: harness).start(session: session.id)
            let launch = try #require(f.world.read { $0.launches.first })
            let hidden = agent != .codex
            #expect(launch.secrets == (hidden ? [name: "sk-citadel-TESTTESTTEST"] : [:]), "\(agent)")
            #expect((launch.environment[name] == nil) == hidden)
            #expect(launch.environment[AgentRunnerLaunch.secretsMarker] == (hidden ? "stdin" : nil))
            #expect(launch.environment["CROW_FAKE"] == "1")
        }
    }

    @Test("a real child reads its secrets on stdin and wasn't started with them; with none, stdin is empty")
    func secretsOnStdin() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.directory.ensure()
        let host = LiveAgentRunnerHost(environment: [:], findExecutable: { _ in nil }, log: { _ in })
        func said(_ secrets: [String: String]) async throws -> String {
            let path = f.directory.root.appendingPathComponent("\(UUID().uuidString).log").path
            var launch = AgentRunnerLaunch(
                executable: "/bin/sh", arguments: ["-c", "/usr/bin/env; echo \"[$(cat)]\""],
                environment: ["PLAIN": "1"].merging(secrets) { $1 }, logPath: path, workingDirectory: "/")
            launch.hide(["KEY", "ABSENT"])
            _ = try host.launch(launch) { _ in }
            func text() -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
            #expect(await Self.eventually { text().contains("]") })
            return text()
        }
        let with = try await said(["KEY": "sk-citadel-TESTTESTTEST"])
        #expect(with.contains(#"[{"KEY":"sk-citadel-TESTTESTTEST"}]"#) && with.contains("PLAIN=1"))
        #expect(!with.contains("KEY=") && with.contains("CROW_RUNNER_SECRETS=stdin"))
        let without = try await said([:])
        #expect(without.contains("[]") && !without.contains("CROW_RUNNER_SECRETS"))
        // More than a pipe surely holds would block crowd: refused.
        await #expect(throws: AgentRunnerHostError.self) { _ = try await said(["KEY": String(repeating: "x", count: 5000)]) }
    }

    @Test("a Grok Build session's `auto` from Settings goes to the runner and isn't stored; by hand it is refused")
    func grokAutoIsTheRunnersToAnswer() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "grok"] }
        f.sessions.update { $0.coderAuto = true }
        let session = f.sessions.add(agent: .grok)
        let supervisor = grokSupervisor(f)
        _ = try await supervisor.start(session: session.id)
        #expect(starts(f).first?["permission_mode"] == .string("auto"))
        #expect(starts(f).first?["run_without_asking"] == nil)
        #expect(f.sessions.read { $0.modes[session.id] } == nil, "auto isn't stored")
        for change in [AgentRuntimeOptionsChange(permissionMode: "auto"), .init(permissionMode: "acceptEdits")] {
            await #expect(throws: AgentRuntimeError.self) {
                try await supervisor.setOptions(session: session.id, options: change, commandID: UUID().uuidString)
            }
        }
    }

    @Test("a Grok Build review, job or Manager is refused before anything starts, also with a runner that would take it")
    func grokRunsWorkSessionsOnly() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "grok"] }
        let supervisor = grokSupervisor(f)
        for kind in [SessionKind.review, .job, .manager] {
            let error = await #expect(throws: AgentRuntimeError.self) {
                _ = try await supervisor.start(session: f.sessions.add(kind: kind, agent: .grok).id)
            }
            #expect(error?.localizedDescription.contains("runs grok for work sessions only") == true, "\(kind)")
        }
        #expect(f.world.read { $0.launches.isEmpty })
        #expect(AgentRuntimeSupervisor.reviewOptionsRefusal(.grok, options: ["review_isolation": .bool(true)]) != nil)
    }

    /// Grok Build can take over a minute to load. The longer wait is its
    /// `start`'s alone: another harness's still fails on time.
    @Test("a Grok Build start that answers late is waited for; an OpenCode one is not")
    func grokStartMayBeSlow() async throws {
        var timing = Fixture.timing
        timing.command = .seconds(1)
        timing.grokStart = .seconds(60)
        for (agent, harness) in [(AgentKind.grok, AgentRuntimeHarness.grok), (.openCode, .opencode)] {
            let f = try Fixture()
            defer { f.cleanUp() }
            f.world.configure = {
                $0.harnesses = ["claude", "opencode", "grok"]
                $0.silent = ["start"]
            }
            let session = f.sessions.add(agent: agent)
            let supervisor = grokSupervisor(f, timing: timing, harness: harness)
            let starting = Task { try await supervisor.start(session: session.id) }
            #expect(await Self.eventually(.seconds(30)) { f.world.read { $0.runners.first }?.frames("start").count == 1 })
            let runner = try #require(f.world.read { $0.runners.first })
            guard harness == .grok else {
                await #expect(throws: AgentRuntimeError.self) { _ = try await starting.value }
                continue
            }
            try await Task.sleep(for: .milliseconds(1500))
            #expect(supervisor.runnerInfo(session: session.id).state == .starting)
            runner.push([
                "type": .string("result"), "ok": .bool(true),
                "command_id": runner.frames("start").first?["command_id"] ?? .null,
            ])
            #expect(try await starting.value.state == .running)
        }
    }

    // MARK: - Antigravity (crow#2044)

    @Test("an Antigravity work session starts its runner with harness antigravity, its binary, its mode and its session id")
    func antigravityStartOptions() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "antigravity"] }
        let session = f.sessions.add(agent: .antigravity, conversation: "a-1", model: "gemini-3-pro", effort: "high")
        f.sessions.update { $0.startOptions[session.id] = ["binary": .string("/elsewhere")] }
        _ = try await grokSupervisor(f, harness: .antigravity).start(session: session.id)

        let options = try #require(starts(f).first)
        #expect(Set(options.keys) == [
            "cwd", "harness", "binary", "permission_mode", "resume", "model", "effort", "import_history",
        ])
        #expect(options["harness"] == .string("antigravity") && options["binary"] == .string("/fake/antigravity"))
        #expect(options["resume"] == .string("a-1") && options["permission_mode"] == .string("plan"))
        #expect(options["model"] == .string("gemini-3-pro") && options["effort"] == .string("high"))
        let record = try #require(f.directory.readRecord(session.id))
        #expect(record.antigravityVersion == "2.0.31" && record.harness == "antigravity")
        #expect(record.claudeVersion == nil && record.grokVersion == nil)
        #expect(AgentRuntimeSupervisor.harness(of: record) == .antigravity)
    }

    @Test("an Antigravity session whose workspace has a gateway is refused with the reason before anything starts")
    func antigravityRefusesAGateway() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "antigravity"] }
        let gateway = WorkspaceGateway(
            baseURL: "https://corveil.io", customHeaders: ["x-citadel-api-key": "sk-citadel-TESTTESTTEST"])
        let why = try #require(AgentRuntimeEnvironment.noRouteRefusal(for: gateway, agent: .antigravity))
        #expect(!why.contains("TESTTESTTEST"))
        var port = f.sessions.port
        port.startRefusal = { _, _ in why }
        var tools = f.tools
        tools.harness = .antigravity
        let supervisor = AgentRuntimeSupervisor(
            directory: f.directory, host: FakeHost(world: f.world), sink: f.sink, sessions: port,
            tools: { [tools] _ in .success(tools) }, timing: Fixture.timing, crowdVersion: "test", log: { _ in })
        let error = await #expect(throws: AgentRuntimeError.self) {
            _ = try await supervisor.start(session: f.sessions.add(agent: .antigravity).id)
        }
        #expect(error?.localizedDescription.contains(why) == true, "\(error?.localizedDescription ?? "")")
        #expect(f.world.read { $0.launches.isEmpty })
    }

    @Test("an Antigravity session's `auto` from Settings goes to the runner; by hand it is refused, and accept edits is taken")
    func antigravityModes() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "antigravity"] }
        f.sessions.update { $0.coderAuto = true }
        let session = f.sessions.add(agent: .antigravity)
        let supervisor = grokSupervisor(f, harness: .antigravity)
        _ = try await supervisor.start(session: session.id)
        #expect(starts(f).first?["permission_mode"] == .string("auto"))
        #expect(starts(f).first?["run_without_asking"] == nil)
        #expect(f.sessions.read { $0.modes[session.id] } == nil, "auto isn't stored")
        await #expect(throws: AgentRuntimeError.self) {
            try await supervisor.setOptions(
                session: session.id, options: .init(permissionMode: "auto"), commandID: UUID().uuidString)
        }
        _ = try await supervisor.setOptions(
            session: session.id, options: .init(permissionMode: "acceptEdits"), commandID: UUID().uuidString)
        #expect(f.sessions.read { $0.modes[session.id] } == "acceptEdits")
    }

    @Test("an Antigravity review, job or Manager is refused before anything starts, also with a runner that would take it")
    func antigravityRunsWorkSessionsOnly() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "antigravity"] }
        let supervisor = grokSupervisor(f, harness: .antigravity)
        for kind in [SessionKind.review, .job, .manager] {
            let error = await #expect(throws: AgentRuntimeError.self) {
                _ = try await supervisor.start(session: f.sessions.add(kind: kind, agent: .antigravity).id)
            }
            #expect(error?.localizedDescription.contains("runs antigravity for work sessions only") == true, "\(kind)")
        }
        #expect(f.world.read { $0.launches.isEmpty })
        #expect(AgentRuntimeSupervisor.reviewOptionsRefusal(.antigravity, options: ["review_isolation": .bool(true)]) != nil)
    }

    @Test("the file that names an Antigravity session's process goes when the session's log does")
    func antigravityOwnerFileIsRemoved() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try f.directory.ensure()
        let id = UUID()
        let path = f.directory.agentOwnerPath(id)
        for file in [path, path + ".tmp"] { #expect(FileManager.default.createFile(atPath: file, contents: Data("{}".utf8))) }
        f.directory.removeLog(id)
        #expect(!FileManager.default.fileExists(atPath: path) && !FileManager.default.fileExists(atPath: path + ".tmp"))
    }

    // MARK: - OpenCode (crow#2037)

    private func opencodeSupervisor(_ f: Fixture) -> AgentRuntimeSupervisor {
        var tools = f.tools
        tools.binaryPath = "/fake/opencode"
        tools.binaryVersion = "2.6.7"
        tools.harness = .opencode
        f.world.configure = { $0.harnesses = ["claude", "codex", "opencode"] }
        return AgentRuntimeSupervisor(
            directory: f.directory, host: FakeHost(world: f.world), sink: f.sink, sessions: f.sessions.port,
            tools: { [tools] harness in
                harness == .opencode ? .success(tools) : .failure(.refused("asked for \(harness.rawValue)"))
            },
            timing: Fixture.timing, crowdVersion: "test", log: { _ in })
    }

    @Test("an OpenCode work session starts its runner with harness opencode, its binary, its mode and its session id")
    func opencodeStartOptions() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(
            agent: .openCode, conversation: "ses_1", model: "anthropic/claude-opus-5-6", effort: "xhigh")
        let gateway: JSONValue = .object(["base_url": .string("https://gw.example/v1")])
        f.sessions.update { $0.startOptions[session.id] = ["gateway": gateway, "binary": .string("/elsewhere")] }
        let supervisor = opencodeSupervisor(f)
        _ = try await supervisor.start(session: session.id)

        let runner = try #require(f.world.read { $0.runners.first })
        let options = try #require(runner.frames("start").first?["options"]?.objectValue)
        #expect(options["harness"] == .string("opencode"))
        #expect(options["binary"] == .string("/fake/opencode"))
        #expect(options["resume"] == .string("ses_1"))
        #expect(options["permission_mode"] == .string("plan"))
        #expect(options["model"] == .string("anthropic/claude-opus-5-6"))
        // A variant the model names, which neither Claude Code nor Codex checks.
        #expect(options["effort"] == .string("xhigh"))
        #expect(options["gateway"] == gateway)
        // None of Claude Code's or Codex's own.
        for key in [
            "claude", "prompt_suggestions", "additional_directories", "writable_roots", "continue",
            "review_isolation", "run_without_asking",
        ] {
            #expect(options[key] == nil, "\(key)")
        }
        let record = try #require(f.directory.readRecord(session.id))
        #expect(record.opencodeVersion == "2.6.7" && record.harness == "opencode")
        #expect(record.claudeVersion == nil && record.codexVersion == nil)
        #expect(AgentRuntimeSupervisor.harness(of: record) == .opencode)
    }

    /// `auto` comes from Settings, and OpenCode has none: the runner is asked
    /// for it, starts in `default` and says so, and that mode is the one kept.
    @Test("asked for auto by Settings, an OpenCode session keeps the mode its runner started in, never auto")
    func opencodeAutoIsTheRunnersToAnswer() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.sessions.update { $0.coderAuto = true }
        let session = f.sessions.add(agent: .openCode)
        let supervisor = opencodeSupervisor(f)
        _ = try await supervisor.start(session: session.id)
        let runner = try #require(f.world.read { $0.runners.first })
        #expect(runner.frames("start").first?["options"]?.objectValue?["permission_mode"] == .string("auto"))
        #expect(f.sessions.read { $0.modes[session.id] } == nil, "auto isn't stored")

        runner.emit(f.event("notice", [
            "level": .string("warning"), "code": .string("permission_mode"), "text": .string("OpenCode has no auto mode."),
            "data": .object(["permission_mode": .string("default"), "previous": .string("auto")]),
        ]))
        #expect(await Self.eventually { f.sessions.read { $0.modes[session.id] } == "default" })
        // Asked for by hand it is refused, and an effort is any variant's name.
        await #expect(throws: AgentRuntimeError.self) {
            try await supervisor.setOptions(
                session: session.id, options: AgentRuntimeOptionsChange(permissionMode: "auto"), commandID: "c1")
        }
        await #expect(throws: AgentRuntimeError.self) {
            try await supervisor.setOptions(
                session: session.id, options: AgentRuntimeOptionsChange(effort: "not an effort"), commandID: "c2")
        }
    }

    /// The `start` options each of `sessions`' runners got, in order.
    private func starts(_ f: Fixture) -> [[String: JSONValue]] {
        f.world.read { $0.runners }.compactMap { $0.frames("start").first?["options"]?.objectValue }
    }

    /// crow#2039: the auto permission settings for jobs, Managers and reviews
    /// are on here, and none of them lets OpenCode run without asking. The
    /// runner is asked for `auto`, starts in `default` and says so, and crowd
    /// stores no `auto`.
    @Test("without the operator's choice no OpenCode session is started without asking, whatever the auto settings say")
    func opencodeNeverUnaskedBySettings() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.sessions.update { $0.coderAuto = true }
        let manager = f.sessions.add(kind: .manager, agent: .openCode)
        // As `JobRunner` creates one with the jobs setting on.
        let job = f.sessions.add(kind: .job, agent: .openCode, mode: "auto")
        let review = f.sessions.add(kind: .review, agent: .openCode)
        f.sessions.update {
            $0.startOptions[review.id] = ["review_isolation": .bool(true)]
            $0.extraDirectories[manager.id] = ["/dev-root"]
        }
        let supervisor = opencodeSupervisor(f)
        for session in [manager, job, review] { _ = try await supervisor.start(session: session.id) }
        let sent = starts(f)
        #expect(sent.count == 3)
        for options in sent {
            #expect(options["permission_mode"] == .string("auto"))
            #expect(options["run_without_asking"] == nil, "so its runner starts in default")
        }
        #expect(f.sessions.read { $0.modes }.isEmpty, "auto isn't stored for any")
        // An extra Manager's development root, as Codex's.
        #expect(sent[0]["writable_roots"] == .array([.string("/dev-root")]))
        #expect(sent[0]["additional_directories"] == nil)
    }

    /// crow#2039: with the choice for a kind, its sessions start in `auto`
    /// with `run_without_asking`, also when the auto settings are off. The
    /// other kinds, and a review with both choices on, don't.
    @Test("the operator's choice starts OpenCode's jobs or Managers without asking, never a review or a work session")
    func opencodeWithoutAsking() async throws {
        for chosen in [Set([SessionKind.job]), [.manager], [.job, .manager]] {
            let f = try Fixture()
            defer { f.cleanUp() }
            f.sessions.update {
                $0.withoutAsking = chosen
                $0.managerAuto = false
            }
            let kinds: [SessionKind] = [.job, .manager, .review, .work]
            // A job's session carries the mode `JobRunner` gave it.
            let sessions = kinds.map {
                f.sessions.add(kind: $0, agent: .openCode, mode: $0 == .job && chosen.contains(.job) ? "auto" : nil)
            }
            f.sessions.update { $0.startOptions[sessions[2].id] = ["review_isolation": .bool(true)] }
            let supervisor = opencodeSupervisor(f)
            for session in sessions { _ = try await supervisor.start(session: session.id) }
            for (kind, options) in zip(kinds, starts(f)) {
                let unasked = chosen.contains(kind)
                #expect(options["run_without_asking"] == (unasked ? .bool(true) : nil), "\(kind) with \(chosen)")
                if unasked { #expect(options["permission_mode"] == .string("auto"), "\(kind)") }
            }
            if chosen.contains(.manager) {
                #expect(f.sessions.read { $0.modes[sessions[1].id] } == "auto")
            }
        }
    }

    /// A Claude Code or Codex session never gets the option: its runner
    /// refuses one it doesn't know.
    @Test("run_without_asking is OpenCode's alone")
    func withoutAskingIsOpencodes() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        f.sessions.update { $0.withoutAsking = [.job, .manager] }
        let supervisor = codexSupervisor(f)
        for agent in [AgentKind.claudeCode, .codex] {
            _ = try await supervisor.start(session: f.sessions.add(kind: .manager, agent: agent).id)
        }
        #expect(starts(f).count == 2)
        #expect(starts(f).allSatisfy { $0["run_without_asking"] == nil })
    }

    /// crow#2039: as for Codex, an OpenCode review whose options don't ask for
    /// the isolation never gets a `start`, and one whose runner doesn't report
    /// it is stopped.
    @Test("an OpenCode review without review_isolation, or on a runner that doesn't confirm it, is refused")
    func opencodeReviewRefusedWithoutIsolation() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let none = f.sessions.add(kind: .review, agent: .openCode)
        let off = f.sessions.add(kind: .review, agent: .openCode)
        f.sessions.update { $0.startOptions[off.id] = ["review_isolation": .bool(false)] }
        let supervisor = opencodeSupervisor(f)
        for review in [none, off] {
            let error = await #expect(throws: AgentRuntimeError.self) {
                _ = try await supervisor.start(session: review.id)
            }
            #expect(error?.localizedDescription.contains("pull request's own config") == true)
            #expect(supervisor.runnerInfo(session: review.id).state == .stopped)
        }
        #expect(starts(f).isEmpty)

        let g = try Fixture()
        defer { g.cleanUp() }
        let review = g.sessions.add(kind: .review, agent: .openCode)
        g.sessions.update { $0.startOptions[review.id] = ["review_isolation": .bool(true)] }
        let older = opencodeSupervisor(g)
        g.world.configure = {
            $0.harnesses = ["claude", "codex", "opencode"]
            $0.answers["start"] = ["harness": .string("opencode")]
        }
        let error = await #expect(throws: AgentRuntimeError.self) { _ = try await older.start(session: review.id) }
        #expect(error?.localizedDescription.contains("older than crowd") == true)
        #expect(older.runnerInfo(session: review.id).state == .stopped)

        // One whose clone put something in: the runner's own refusal is what
        // the operator reads, and it is stopped.
        let h = try Fixture()
        defer { h.cleanUp() }
        let hostile = h.sessions.add(kind: .review, agent: .openCode)
        h.sessions.update { $0.startOptions[hostile.id] = ["review_isolation": .bool(true)] }
        let refusing = opencodeSupervisor(h)
        h.world.configure = {
            $0.harnesses = ["claude", "codex", "opencode"]
            $0.failing["start"] = "OpenCode loaded the pull request's plugin"
        }
        let refused = await #expect(throws: AgentRuntimeError.self) { _ = try await refusing.start(session: hostile.id) }
        #expect(refused?.localizedDescription.contains("OpenCode loaded the pull request's plugin") == true)
        #expect(await Self.eventually { refusing.runnerInfo(session: hostile.id).state == .stopped })
    }

    /// Setting `auto` by hand (crow#2039): refused without the choice, and
    /// with it the runner is told both, since it may have started before the
    /// choice was made.
    @Test("setOptions takes auto for an OpenCode Manager only with the operator's choice, and tells its runner so")
    func opencodeSetAuto() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = f.sessions.add(kind: .manager, agent: .openCode, mode: "default")
        let supervisor = opencodeSupervisor(f)
        _ = try await supervisor.start(session: manager.id)
        let runner = try #require(f.world.read { $0.runners.first })
        let auto = AgentRuntimeOptionsChange(permissionMode: "auto")
        let error = await #expect(throws: AgentRuntimeError.self) {
            try await supervisor.setOptions(session: manager.id, options: auto, commandID: "c1")
        }
        #expect(error?.localizedDescription.contains("no sandbox") == true)
        #expect(runner.frames("set_options").isEmpty)

        f.sessions.update { $0.withoutAsking = [.manager] }
        _ = try await supervisor.setOptions(session: manager.id, options: auto, commandID: "c2")
        #expect(runner.frames("set_options").last?["options"] == .object([
            "permission_mode": .string("auto"), "run_without_asking": .bool(true),
        ]))
        // Any other mode names no choice.
        _ = try await supervisor.setOptions(
            session: manager.id, options: AgentRuntimeOptionsChange(permissionMode: "acceptEdits"), commandID: "c3")
        #expect(runner.frames("set_options").last?["options"] == .object(["permission_mode": .string("acceptEdits")]))
    }

    /// crow#2039: turning the choice off reaches the sessions that run now. A
    /// runner that didn't take it is told again on the next pass, and only
    /// OpenCode sessions in `auto` whose choice is gone are told.
    @Test("turning off running without asking tells each live session's runner to ask, until it has")
    func opencodeAsksAgain() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.sessions.update { $0.withoutAsking = [.job, .manager] }
        let manager = f.sessions.add(kind: .manager, agent: .openCode, mode: "auto")
        let job = f.sessions.add(kind: .job, agent: .openCode, mode: "auto")
        let asking = f.sessions.add(kind: .manager, agent: .openCode, mode: "default")
        let supervisor = opencodeSupervisor(f)
        for session in [manager, job, asking] { _ = try await supervisor.start(session: session.id) }
        let runners = f.world.read { $0.runners }
        #expect(runners.count == 3)
        func told(_ i: Int) -> [JSONValue?] { runners[i].frames("set_options").map { $0["options"] } }
        let ask = JSONValue.object(["run_without_asking": .bool(false)])

        await supervisor.reconcileWithoutAsking()
        // The Managers' choice goes; the first runner refuses the first call.
        runners[0].failing["set_options"] = "busy"
        f.sessions.update { $0.withoutAsking = [.job] }
        await supervisor.reconcileWithoutAsking()
        #expect(await Self.eventually { told(0) == [ask] })
        #expect(f.sessions.read { $0.sessions[manager.id]?.agentPermissionMode } == "auto")

        // The next reap tries again; the runner's notice settles it.
        runners[0].failing = [:]
        #expect(await Self.eventually {
            await supervisor.reap()
            return told(0).count >= 2
        })
        #expect(told(0).allSatisfy { $0 == ask })
        runners[0].emit(f.event("notice", [
            "level": .string("warning"), "code": .string("permission_mode"), "text": .string("It asks again."),
            "data": .object(["permission_mode": .string("default"), "previous": .string("auto")]),
        ]))
        #expect(await Self.eventually { f.sessions.read { $0.modes[manager.id] } == "default" })
        let count = told(0).count
        await supervisor.reconcileWithoutAsking()
        try await Task.sleep(for: .milliseconds(50))
        #expect(told(0).count == count, "told once it stands in default: never again")
        #expect(told(1).isEmpty, "the jobs' choice still stands")
        #expect(told(2).isEmpty, "it was asking already")
    }

    @Test("a start the gateway refuses leaves no runner and no record, and says why")
    func opencodeStartRefused() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let session = f.sessions.add(agent: .openCode)
        var port = f.sessions.port
        port.startRefusal = { _, environment in
            environment["CROW_FAKE"] == "1" ? "Crow couldn't read its workspace's gateway key." : nil
        }
        var tools = f.tools
        tools.harness = .opencode
        let supervisor = AgentRuntimeSupervisor(
            directory: f.directory, host: FakeHost(world: f.world), sink: f.sink, sessions: port,
            tools: { [tools] _ in .success(tools) }, timing: Fixture.timing, crowdVersion: "test", log: { _ in })
        do {
            _ = try await supervisor.start(session: session.id)
            Issue.record("started past the gateway")
        } catch let AgentRuntimeError.refused(why) {
            #expect(why.contains("can't start on the SDK runtime. Crow couldn't read its workspace's gateway key."))
        }
        #expect(f.world.read { $0.launches.isEmpty })
        #expect(f.directory.readRecord(session.id) == nil)
    }

    @Test("a runner's record names its harness; one from before crow#2037 is read by its versions")
    func recordHarness() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var record = try f.record(UUID(), pid: 7_100, startTime: 9)
        record.harness = nil
        #expect(AgentRuntimeSupervisor.harness(of: record) == .claude)
        record.codexVersion = "codex-cli 0.171.0"
        #expect(AgentRuntimeSupervisor.harness(of: record) == .codex)
        record.harness = "opencode"
        #expect(AgentRuntimeSupervisor.harness(of: record) == .opencode)
        // One a newer crowd started matches no session here.
        record.harness = "later"
        #expect(AgentRuntimeSupervisor.harness(of: record) == .unknown("later"))
        let encoded = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        #expect(encoded.contains("\"harness\":\"later\""))
    }

    /// crow#1875: a Codex review's runner keeps the clone's config out
    /// (`review_isolation`, which the bridge turns into an untrusted project
    /// and no project docs), in the review posture (D12): `auto` with
    /// `reviewAutoPermissionMode`, else `default`. The Codex form of
    /// `reviewStartOptions`.
    @Test("a Codex review starts with review_isolation and the review permission posture")
    func codexReviewStartOptions() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        let review = f.sessions.add(kind: .review, agent: .codex)
        let manual = f.sessions.add(kind: .review, agent: .codex)
        f.sessions.update {
            $0.startOptions[review.id] = ["review_isolation": .bool(true)]
            $0.startOptions[manual.id] = ["review_isolation": .bool(true)]
        }
        let supervisor = codexSupervisor(f)
        #expect(try await supervisor.start(session: review.id).state == .running)
        f.sessions.update { $0.reviewAuto = false }
        #expect(try await supervisor.start(session: manual.id).state == .running)

        let starts = f.world.read { $0.runners }.compactMap { $0.frames("start").first?["options"]?.objectValue }
        #expect(starts.count == 2)
        for options in starts {
            #expect(options["harness"]?.stringValue == "codex")
            #expect(options["review_isolation"] == .bool(true))
            // Claude Code's isolation is no part of a Codex start.
            #expect(options["setting_sources"] == nil)
        }
        #expect(starts.map { $0["permission_mode"]?.stringValue } == ["auto", "default"])
    }

    /// crow#1875: as for Claude Code (#1635), a Codex review whose options
    /// don't keep the clone's config out never gets a `start`, and one whose
    /// runner doesn't report that it did is stopped: an older bundle would
    /// load the pull request's `.codex/`.
    @Test("a Codex review without review_isolation, or on a runner that doesn't apply it, is refused")
    func codexReviewRefusedWithoutIsolation() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        let none = f.sessions.add(kind: .review, agent: .codex)
        // Claude Code's isolation keeps nothing out of Codex.
        let claudeOnly = f.sessions.add(kind: .review, agent: .codex)
        let off = f.sessions.add(kind: .review, agent: .codex)
        f.sessions.update {
            $0.startOptions[claudeOnly.id] = ["setting_sources": .array([.string("user")])]
            $0.startOptions[off.id] = ["review_isolation": .bool(false)]
        }
        let supervisor = codexSupervisor(f)
        for review in [none, claudeOnly, off] {
            do {
                _ = try await supervisor.start(session: review.id)
                Issue.record("a Codex review started without review_isolation")
            } catch AgentRuntimeError.refused(let why) {
                #expect(why.contains("pull request's own config"))
            }
            #expect(supervisor.runnerInfo(session: review.id).state == .stopped)
        }
        let runners = f.world.read { $0.runners }
        #expect(runners.allSatisfy { $0.frames("start").isEmpty })

        // An older runner: its `start` answer doesn't report the isolation.
        let g = try Fixture()
        defer { g.cleanUp() }
        g.world.configure = {
            $0.harnesses = ["claude", "codex"]
            $0.answers["start"] = [:]
        }
        let review = g.sessions.add(kind: .review, agent: .codex)
        g.sessions.update { $0.startOptions[review.id] = ["review_isolation": .bool(true)] }
        let older = codexSupervisor(g)
        do {
            _ = try await older.start(session: review.id)
            Issue.record("a Codex review started on a runner that doesn't apply review_isolation")
        } catch AgentRuntimeError.refused(let why) {
            #expect(why.contains("older than crowd"))
        }
        #expect(older.runnerInfo(session: review.id).state == .stopped)
        // A Codex work session asks for no isolation, so that runner will do.
        let work = g.sessions.add(agent: .codex)
        #expect(try await older.start(session: work.id).state == .running)
    }

    /// crow#1875: an extra Codex Manager's development root reaches its
    /// runner as `writable_roots`, Codex's form of Claude Code's
    /// `additional_directories`, which a Codex start never carries.
    @Test("a Codex Manager's extra folders are its runner's writable_roots")
    func codexManagerWritableRoots() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        let manager = f.sessions.add(kind: .manager, agent: .codex)
        let primary = f.sessions.add(kind: .manager, agent: .codex)
        let claude = f.sessions.add(kind: .manager)
        f.sessions.update {
            $0.extraDirectories[manager.id] = ["/dev-root"]
            $0.extraDirectories[claude.id] = ["/dev-root"]
        }
        let supervisor = codexSupervisor(f)
        for session in [manager, primary, claude] { _ = try await supervisor.start(session: session.id) }

        let starts = f.world.read { $0.runners }.compactMap { $0.frames("start").first?["options"]?.objectValue }
        #expect(starts.count == 3)
        #expect(starts[0]["writable_roots"] == .array([.string("/dev-root")]))
        #expect(starts[0]["additional_directories"] == nil)
        // A Manager with no extra folder sends none.
        #expect(starts[1]["writable_roots"] == nil)
        // Claude Code's Manager keeps its own option.
        #expect(starts[2]["additional_directories"] == .array([.string("/dev-root")]))
        #expect(starts[2]["writable_roots"] == nil)
    }

    /// crow#1875: a Codex session's `usage.updated` windows are its
    /// account's, so the host's runtime status shows them: the supervisor
    /// keeps the newest of each in the ledger. A Claude Code session's stay
    /// out of it (Claude's usage comes from `claude-auth-status`).
    @Test("a Codex session's usage.updated windows land in the Codex usage ledger, a Claude session's don't")
    func codexUsageUpdatesTheLedger() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["claude", "codex"] }
        let ledger = CodexUsageLedger()
        let codex = f.sessions.add(agent: .codex)
        let claude = f.sessions.add()
        let supervisor = codexSupervisor(f, codexUsage: ledger)
        _ = try await supervisor.start(session: claude.id)
        _ = try await supervisor.start(session: codex.id)
        let runners = f.world.read { $0.runners }
        #expect(runners.count == 2)

        func window(_ name: String, _ used: Int, _ status: String = "allowed") -> JSONValue {
            .object([
                "window": .string(name), "status": .string(status), "used_percent": .int(used),
                "resets_at": .string("2026-12-22T18:00:00Z"),
            ])
        }
        runners[0].emit(f.event("usage.updated", ["rate_limits": .array([window("five_hour", 99)])]))
        runners[1].emit(f.event("usage.updated", [
            "rate_limits": .array([window("seven_day", 40), window("five_hour", 12)]),
            "rate_limits_available": .bool(true),
        ]))
        #expect(await Self.eventually { ledger.snapshot().count == 2 })
        let readings = ledger.snapshot()
        #expect(readings.map(\.limit.window) == ["five_hour", "seven_day"])
        #expect(readings.map(\.limit.usedPercent) == [12, 40])
        #expect(readings.first?.limit.resetsAt == "2026-12-22T18:00:00Z")
    }

    @Test("a window a Codex session re-sends keeps the time Codex reported it, so it can't replace a newer reading")
    func codexUsageKeepsTheNewestReadingAcrossSessions() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.world.configure = { $0.harnesses = ["codex"] }
        let ledger = CodexUsageLedger()
        let a = f.sessions.add(agent: .codex)
        let b = f.sessions.add(agent: .codex)
        let supervisor = codexSupervisor(f, codexUsage: ledger)
        _ = try await supervisor.start(session: a.id)
        _ = try await supervisor.start(session: b.id)
        let runners = f.world.read { $0.runners }
        #expect(runners.count == 2)

        func window(_ name: String, _ used: Int, at: String) -> JSONValue {
            .object([
                "window": .string(name), "status": .string("allowed"), "used_percent": .int(used),
                "resets_at": .string("2026-12-29T18:00:00Z"), "observed_at": .string(at),
            ])
        }
        func weekly() -> Double? { ledger.snapshot().first { $0.limit.window == "seven_day" }?.limit.usedPercent }
        // A reads the week at 20%; then B, later, at 60%.
        runners[0].emit(f.event("usage.updated", ["rate_limits": .array([window("seven_day", 20, at: "2026-12-22T03:00:00.000Z")])]))
        #expect(await Self.eventually { weekly() == 20 })
        runners[1].emit(f.event("usage.updated", ["rate_limits": .array([window("seven_day", 60, at: "2026-12-22T03:05:00.000Z")])]))
        #expect(await Self.eventually { weekly() == 60 })
        // A's next update has a new 5-hour reading and re-sends its old week.
        runners[0].emit(f.event("usage.updated", [
            "rate_limits": .array([
                window("five_hour", 30, at: "2026-12-22T03:10:00.000Z"), window("seven_day", 20, at: "2026-12-22T03:00:00.000Z"),
            ]),
        ]))
        #expect(await Self.eventually { ledger.snapshot().count == 2 })
        #expect(weekly() == 60, "the newer reading stays")
        let observed = ledger.snapshot().map(\.observedAt)
        #expect(observed == [
            AgentRuntimeRateLimit.date("2026-12-22T03:10:00.000Z"),
            AgentRuntimeRateLimit.date("2026-12-22T03:05:00.000Z"),
        ].compactMap { $0 })
    }

    @Test("set_options checks a mode and effort against the session's harness")
    func codexSetOptionsChecksTheHarness() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let codex = f.sessions.add(agent: .codex)
        let claude = f.sessions.add()
        let supervisor = codexSupervisor(f)
        // Not running: the change is kept for the next start.
        let receipt = try await supervisor.setOptions(
            session: codex.id, options: AgentRuntimeOptionsChange(permissionMode: "auto", effort: "minimal"), commandID: "c1")
        #expect(receipt.applied == .nextStart)
        #expect(f.sessions.read { $0.sessions[codex.id]?.agentEffort } == "minimal")
        await #expect(throws: AgentRuntimeError.self) {
            try await supervisor.setOptions(
                session: claude.id, options: AgentRuntimeOptionsChange(effort: "minimal"), commandID: "c2")
        }
        await #expect(throws: AgentRuntimeError.self) {
            try await supervisor.setOptions(
                session: codex.id, options: AgentRuntimeOptionsChange(effort: "max"), commandID: "c3")
        }
    }

    @Test("the runner's own shutdown fits inside crowd's stop window, so crowd's SIGTERM only meets a stuck runner")
    func runnerShutdownFitsTheStopWindow() throws {
        let source = try String(contentsOf: Self.agentRuntimeDir.appendingPathComponent("runner-core.mjs"), encoding: .utf8)
        func timeout(_ name: String) throws -> Int {
            let match = try #require(source.firstMatch(of: try Regex("\\b\(name): ([0-9_]+),")))
            let digits = String(match.output[1].substring ?? "").replacingOccurrences(of: "_", with: "")
            return try #require(Int(digits))
        }
        let runnerWorst = try timeout("claudeExit") + timeout("shutdownKill") + timeout("finalAck")
        let window = AgentRuntimeSupervisor.Timing().stopWait.components
        let windowMs = Int(window.seconds) * 1_000 + Int(window.attoseconds / 1_000_000_000_000_000)
        #expect(runnerWorst < windowMs, "runner shutdown \(runnerWorst) ms, crowd's window \(windowMs) ms")
    }

    @Test("the runner's query options never set continue, and keep hooks on")
    func runnerNeverContinues() throws {
        let source = try String(contentsOf: Self.agentRuntimeDir.appendingPathComponent("runner-core.mjs"), encoding: .utf8)
        let start = try #require(source.range(of: "export function runnerQueryOptions"))
        let body = source[start.lowerBound...].prefix(1_500)
        #expect(!body.contains("continue:"))
        #expect(!body.contains("disableAllHooks"))
        // A work session loads Claude Code's three sources; a review's come
        // from crowd (crow#1635).
        #expect(body.contains("settingSources: settingSources || DEFAULT_SETTING_SOURCES"))
        #expect(source.contains("export const DEFAULT_SETTING_SOURCES = ['user', 'project', 'local'];"))
    }

    // MARK: - Live

    /// A real runner: node, the built bundle and the operator's `claude`. One
    /// short turn, then a long one with a crowd "restart" in the middle of it
    /// (detach while `claude` is writing, then a second supervisor reattaches
    /// and stores the rest from the journal), and a clean stop. Calls the
    /// model (a few cents), so it only runs when asked:
    ///
    ///     bash scripts/build-agent-runtime.sh
    ///     CROW_LIVE_AGENT_SDK=1 swift test --package-path Packages/CrowDaemon --filter AgentRuntimeSupervisor
    ///
    /// `CROW_LIVE_CWD` is the folder the session runs in (default: a temp
    /// folder). `claude` signs in as it would there, so where a folder's own
    /// settings carry the sign-in, point it at one that does.
    @Test("Live: a detached runner keeps a turn going through a crowd restart, and stops clean",
          .enabled(if: ProcessInfo.processInfo.environment["CROW_LIVE_AGENT_SDK"] == "1"))
    func liveRunner() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let bundleDir = repo.appendingPathComponent("Packages/CrowDaemon/Sources/CrowDaemon/Resources/agent-runtime")
        let bundle = try AgentRuntimeBundle.load(directory: bundleDir).get()
        let node = try #require(AgentRuntimeStatusService.Host.liveNode())
        let claude = try #require(ShellEnvironment.shared.findExecutable("claude"))
        let tools = AgentRuntimeSupervisor.Tools(
            nodePath: node, binaryPath: claude, bundle: bundle, nodeVersion: nil, binaryVersion: nil)
        f.sessions.update {
            $0.env = ShellEnvironment.shared.env
            if let cwd = ProcessInfo.processInfo.environment["CROW_LIVE_CWD"], !cwd.isEmpty { $0.worktree = cwd }
        }
        let session = f.sessions.add()
        let host = LiveAgentRunnerHost(findExecutable: { ShellEnvironment.shared.findExecutable($0) }, log: { print($0) })
        func supervisor() -> AgentRuntimeSupervisor {
            AgentRuntimeSupervisor(
                directory: f.directory, host: host, sink: f.sink, sessions: f.sessions.port,
                tools: { _ in .success(tools) }, crowdVersion: "live-test", log: { print("[supervisor] \($0)") })
        }

        let first = supervisor()
        let started = try await first.start(session: session.id)
        #expect(started.state == .running)
        let pid = try #require(started.pid)
        try await first.send(session: session.id, content: [.text("Reply with just the word OK.")], commandID: UUID(), mode: .start)
        func isTurnEnd(_ e: AgentRuntimeStoredEvent) -> Bool {
            e.event.objectValue?["type"]?.stringValue == "turn.completed"
        }
        func turnsEnded() async -> Int { await f.stored(session.id).filter(isTurnEnd).count }
        #expect(await Self.eventually(.seconds(180)) { await turnsEnded() == 1 })
        // A turn that couldn't reach the model ends too, as failed: this one must have answered.
        let firstEnd = await f.stored(session.id).first(where: isTurnEnd)?.event.objectValue?["payload"]?.objectValue
        guard firstEnd?["status"]?.stringValue == "completed" else {
            Issue.record("the first turn didn't complete: \(firstEnd?["failure"].map { "\($0)" } ?? "no failure given"). Signed in? See CROW_LIVE_CWD.")
            // A detached runner outlives a test that stops early: stop it.
            try? await first.stop(session: session.id, reason: "stopped")
            return
        }
        #expect(f.sessions.read { $0.conversations[session.id]?.isEmpty == false })

        // A long turn, and crowd restarts in the middle of it: once `claude`
        // has started writing the answer (its text item is stored), the first
        // crowd goes away.
        func runnerSeqs() async -> [Int] {
            await f.stored(session.id).filter { $0.runnerID == started.runnerID }.map(\.runnerSeq)
        }
        let beforeTurn = await runnerSeqs().max() ?? 0
        let longTurn = UUID()
        try await first.send(
            session: session.id, content: [.text("Write the numbers from 1 to 200, one per line, and nothing else.")],
            commandID: longTurn, mode: .start)
        func isAnswerText(_ e: AgentRuntimeStoredEvent) -> Bool {
            let o = e.event.objectValue
            let type = o?["type"]?.stringValue
            return type == "item.delta"
                || (type == "item.upserted" && o?["payload"]?.objectValue?["kind"]?.stringValue == "assistant_message")
        }
        #expect(await Self.eventually(.seconds(60)) {
            await f.stored(session.id).contains { $0.runnerSeq > beforeTurn && isAnswerText($0) }
        })
        await first.detachAll()
        let detachedAt = await runnerSeqs().max() ?? 0
        #expect(await turnsEnded() == 1, "the turn was still running when crowd went away")
        // The turn goes on with no crowd connected; its events wait in the journal.
        try await Task.sleep(for: .seconds(3))
        #expect(AgentRunnerProcesses.isAlive(pid))

        let second = supervisor()
        await second.bootstrap()
        #expect(second.runnerInfo(session: session.id).runnerID == started.runnerID)
        #expect(second.runnerInfo(session: session.id).pid == pid)
        // The same runner finishes the turn, and the next crowd stores the rest.
        #expect(await Self.eventually(.seconds(180)) { await turnsEnded() == 2 })
        #expect(await Self.eventually { second.runnerInfo(session: session.id).state == .running })
        #expect(AgentRunnerProcesses.isAlive(pid))
        let seqs = await runnerSeqs()
        #expect(seqs == seqs.sorted() && Set(seqs).count == seqs.count, "stored once each, in order")
        #expect(seqs.contains { $0 > detachedAt }, "events from while crowd was away were stored")
        // A gap is a snapshot or delta the journal dropped once a newer
        // snapshot of its item came: only after the detach, and only before
        // such a snapshot.
        let stored = await f.stored(session.id).filter { $0.runnerID == started.runnerID }
        let snapshots = stored.filter { $0.event.objectValue?["type"]?.stringValue == "item.upserted" }.map(\.runnerSeq)
        let missing = Set(1...(seqs.max() ?? 1)).subtracting(seqs).sorted()
        for gap in missing {
            #expect(gap > detachedAt && snapshots.contains { $0 > gap }, "runner_seq \(gap) is missing")
        }
        // The long turn is its own turn, completed, with its answer in it.
        let longTurnID = "turn:claude:\(longTurn.uuidString.lowercased())"
        let ends = stored.compactMap { e -> String? in
            guard isTurnEnd(e), let p = e.event.objectValue?["payload"]?.objectValue,
                  p["turn_id"]?.stringValue == longTurnID else { return nil }
            return p["status"]?.stringValue
        }
        #expect(ends == ["completed"])
        // Everything crowd stored is the runtime event contract: it decodes
        // as `AgentRuntimeEvent`, as the session event store (#1619) reads it.
        for e in await f.stored(session.id) {
            let data = try JSONEncoder().encode(e.event)
            #expect((try? JSONDecoder().decode(AgentRuntimeEvent.self, from: data)) != nil,
                    "event \(e.eventID) isn't a runtime event: \(String(decoding: data, as: UTF8.self).prefix(300))")
        }

        try await second.stop(session: session.id, reason: "stopped")
        #expect(!AgentRunnerProcesses.isAlive(pid))
        #expect(!FileManager.default.fileExists(atPath: f.directory.recordPath(session.id)))
        #expect(!FileManager.default.fileExists(atPath: f.directory.socketPath(session.id)))
        #expect(await f.storedTypes(session.id).last == "session.ended")
    }
}
