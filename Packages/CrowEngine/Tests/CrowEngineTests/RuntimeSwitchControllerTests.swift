import Foundation
import Testing
import CrowClaude
import CrowCore
import CrowPersistence
@testable import CrowEngine

/// crow#1624: switching a work session between the terminal and the SDK
/// runtime keeps its conversation. Fakes stand in for the SDK runner
/// supervisor (#1618), tmux, the process table and the clock, so nothing here
/// reads live config, transcripts, tmux or processes (ADR 0012).
@Suite("RuntimeSwitchController")
@MainActor
struct RuntimeSwitchControllerTests {

    // MARK: - Fakes

    /// One ordered log the runtime, tmux and the process table all write to,
    /// so a test can tell what happened before what.
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func add(_ entry: String) { lock.withLock { entries.append(entry) } }
        var all: [String] { lock.withLock { entries } }
    }

    /// A process table and a clock. `sleep` moves time; a process is gone once
    /// its `exitsAt` passes or it gets SIGKILL (unless it ignores that too).
    final class World: AgentProcessTable, @unchecked Sendable {
        struct Proc {
            var parent: Int32
            var started: UInt64
            var exitsAt: TimeInterval?
            var killed = false
            /// Once it exits, an unrelated process gets the same pid.
            var reusedBy: (at: TimeInterval, started: UInt64)?
        }
        private let lock = NSLock()
        private var t: TimeInterval = 0
        private var procs: [Int32: Proc] = [:]
        private var kills: [(Int32, Int32)] = []
        let log: Log

        init(log: Log) { self.log = log }

        func add(
            _ pid: Int32, parent: Int32 = 1, started: UInt64? = nil, exitsAt: TimeInterval?,
            reusedBy: (at: TimeInterval, started: UInt64)? = nil
        ) {
            lock.withLock {
                procs[pid] = Proc(
                    parent: parent, started: started ?? UInt64(pid) * 10, exitsAt: exitsAt, reusedBy: reusedBy)
            }
        }

        var time: TimeInterval { lock.withLock { t } }
        var now: Date { Date(timeIntervalSince1970: 1_800_000_000 + time) }
        var killed: [(pid: Int32, signal: Int32)] { lock.withLock { kills.map { ($0.0, $0.1) } } }

        func advance(_ d: Duration) {
            let c = d.components
            lock.withLock { t += Double(c.seconds) + Double(c.attoseconds) / 1e18 }
        }

        func descendants(of pid: Int32) -> [Int32] {
            lock.withLock {
                var out: [Int32] = []
                var queue = [pid]
                while let next = queue.first {
                    queue.removeFirst()
                    let children = procs.filter { $0.value.parent == next }.map(\.key).sorted()
                    out += children
                    queue += children
                }
                return out
            }
        }

        func startTime(_ pid: Int32) -> UInt64? {
            lock.withLock {
                guard let p = procs[pid], !p.killed else { return nil }
                if let exits = p.exitsAt, t >= exits {
                    if let reuse = p.reusedBy, t >= reuse.at { return reuse.started }
                    return nil
                }
                return p.started
            }
        }

        /// Any of `pids` still alive with the start time it had.
        func anyAlive(_ pids: [Int32]) -> Bool { pids.contains { startTime($0) != nil } }

        func kill(_ pid: Int32, signal: Int32) {
            lock.withLock {
                kills.append((pid, signal))
                if signal == SIGKILL { procs[pid]?.killed = true }
            }
            log.add("kill \(pid)")
        }
    }

    /// The SDK runner supervisor (#1618), as the switch sees it.
    final class FakeRuntime: AgentRuntimeControl, @unchecked Sendable {
        private let lock = NSLock()
        private var info: AgentRunnerInfo = .stopped
        private var startFailure: AgentRuntimeError?
        private var stopFailure: AgentRuntimeError?
        private var storeFailure: AgentRuntimeError?
        private var calls: [String] = []
        let log: Log
        /// Runs inside `start`, before it returns: what the world looked like.
        var onStart: (@Sendable () async -> Void)?
        /// Runs inside `status`, before it answers: work that slips into the
        /// switch's await.
        var onStatus: (@Sendable () async -> Void)?

        init(log: Log) { self.log = log }

        func set(
            turnState: String? = nil, pending: [String] = [], tasks: [String] = [], state: AgentRunnerState = .running
        ) {
            lock.withLock {
                info = AgentRunnerInfo(state: state, turnState: turnState, pendingRequests: pending, liveTasks: tasks)
            }
        }
        func failStart(_ why: String) { lock.withLock { startFailure = .refused(why) } }
        func failEventStore(_ why: String) { lock.withLock { storeFailure = .refused(why) } }
        func failStop(_ why: String) { lock.withLock { stopFailure = .unavailable(why) } }
        func stopWorks() { lock.withLock { stopFailure = nil } }
        var recorded: [String] { lock.withLock { calls } }

        private func record(_ call: String) {
            lock.withLock { calls.append(call) }
            log.add(call)
        }

        func openEventStore() async throws {
            if let failure = lock.withLock({ storeFailure }) { throw failure }
        }
        func start(session: UUID) async throws -> AgentRunnerInfo {
            record("start")
            await onStart?()
            if let failure = lock.withLock({ startFailure }) { throw failure }
            set(turnState: "idle")
            return runnerInfo(session: session)
        }
        func send(
            session: UUID, content: [AgentRuntimeContentBlock], attachments: [AgentRuntimeAttachment], commandID: UUID,
            mode: AgentRuntimeSendMode
        ) async throws {
            record("send")
        }
        func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws {
            record("respond")
        }
        func interrupt(session: UUID, commandID: String) async throws {
            record("interrupt")
            set(turnState: "interrupted")
        }
        func forceStop(session: UUID, commandID: String) async throws { record("force_stop") }
        func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
            -> AgentOptionsReceipt
        {
            record("set_options")
            return AgentOptionsReceipt(applied: .now)
        }
        func catalog(session: UUID) async throws -> AgentRuntimeCatalog { throw AgentRuntimeError.notRunning }
        func cachedCatalog(session: UUID) -> AgentRuntimeCatalog? { nil }
        func stop(session: UUID, reason: String) async throws {
            record("stop \(reason)")
            if let failure = lock.withLock({ stopFailure }) { throw failure }
            lock.withLock { info = .stopped }
        }
        func status(session: UUID) async -> AgentRunnerInfo {
            record("status")
            await onStatus?()
            return runnerInfo(session: session)
        }
        nonisolated func runnerInfo(session: UUID) -> AgentRunnerInfo { lock.withLock { info } }
    }

    /// What the switch reads from the host besides the runtime.
    final class Host {
        var flag = true
        var transcripts: Set<String> = ["conv-1"]
        var panePIDs: [UUID: Int32] = [:]
        /// What tmux says runs in each pane with a window; nil when the read fails.
        var paneCommands: [UUID: String]? = [:]
        /// The next pane-pid reads that fail, as a tmux timeout would.
        var panePIDFailures = 0
        var destroyed: [UUID] = []
        var tmuxUp = true
        /// What the daemon would have turned into notifications.
        var problems: [(UUID, String)] = []
        /// The review clone prep fails with this (crow#1635).
        var reviewPrepFailure: String?

        func panePID(_ id: UUID) -> Int32? {
            if panePIDFailures > 0 { panePIDFailures -= 1; return nil }
            return panePIDs[id]
        }
    }

    @MainActor
    struct Fixture {
        let service: SessionService
        let appState: AppState
        let store: JSONStore
        let runtime: FakeRuntime
        let world: World
        let host: Host
        let log: Log
        let session: Session
        let root: URL

        var current: Session { appState.sessions.first { $0.id == session.id }! }
        var terminals: [SessionTerminal] { appState.terminals(for: session.id) }
        var managed: [SessionTerminal] { terminals.filter(\.isManaged) }
        var stored: Session? { store.data.sessions.first { $0.id == session.id } }
    }

    private func fixture(
        runtime: AgentRuntime = .sdk,
        kind: SessionKind = .work,
        agent: AgentKind = .claudeCode,
        conversation: String? = "conv-1",
        mode: String? = "acceptEdits",
        withRuntime: Bool = true,
        id: UUID = UUID()
    ) -> Fixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1624-\(UUID().uuidString)")
        let worktree = root.appendingPathComponent("repo-1624")
        try? FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        let appState = AppState()
        let service = SessionService(store: store, appState: appState)
        let log = Log()
        let world = World(log: log)
        let fake = FakeRuntime(log: log)
        let host = Host()

        var session = Session(
            id: id, name: "switchy", kind: kind, agentKind: agent, agentRuntime: runtime, agentPermissionMode: mode)
        session.harnessConversationID = conversation
        appState.sessions = [session]
        appState.worktrees[session.id] = [
            SessionWorktree(
                sessionID: session.id, repoName: "repo", repoPath: root.appendingPathComponent("repo").path,
                worktreePath: worktree.path, branch: "feature/crow-1624", isPrimary: true),
        ]
        store.mutate { data in data.sessions = [session] }

        service.terminalRegistrar = { registration in
            guard host.tmuxUp else { return nil }
            log.add("open")
            return TmuxBinding(
                socketPath: root.appendingPathComponent("tmux.sock").path, sessionName: "crow-cockpit",
                windowIndex: 1, windowID: "@1")
        }
        service.handoffCrowBinary = { "/opt/crow/bin/crow" }
        if withRuntime { service.agentRuntime = fake }
        service.onRuntimeSwitchProblem = { session, body in host.problems.append((session.id, body)) }
        service.runtimeSwitch.ports = RuntimeSwitchController.Ports(
            sdkRuntimeEnabled: { host.flag },
            transcriptExists: { id, _ in host.transcripts.contains(id) },
            panePID: { host.panePID($0.id) },
            destroyTerminal: { terminal in
                host.destroyed.append(terminal.id)
                log.add("destroy \(terminal.name)")
            },
            paneCommands: { host.paneCommands },
            processes: world,
            now: { world.now },
            sleep: { world.advance($0) },
            prepareReviewTerminal: { session, worktree in
                log.add("review prep \(worktree?.worktreePath == nil ? "none" : "clone")")
                if let why = host.reviewPrepFailure { throw ReviewTerminalPrepError(why) }
            })
        return Fixture(
            service: service, appState: appState, store: store, runtime: fake, world: world, host: host,
            log: log, session: session, root: root)
    }

    /// A managed agent terminal (already launched) and a Shell tab.
    @discardableResult
    private func addTerminals(_ f: Fixture, panePID: Int32? = nil) -> (agent: SessionTerminal, shell: SessionTerminal) {
        let agent = SessionTerminal(sessionID: f.session.id, name: "Claude Code", cwd: "/wt", isManaged: true)
        let shell = SessionTerminal(sessionID: f.session.id, name: "Shell", cwd: "/wt", isManaged: false)
        f.appState.terminals[f.session.id] = [agent, shell]
        f.appState.terminalReadiness[agent.id] = .agentLaunched
        f.appState.activeTerminalID[f.session.id] = agent.id
        f.store.mutate { data in data.terminals = [agent, shell] }
        if let panePID {
            f.host.panePIDs[agent.id] = panePID
            f.host.paneCommands?[agent.id] = "claude"
        }
        return (agent, shell)
    }

    private func cleanUp(_ f: Fixture) {
        try? FileManager.default.removeItem(at: f.root)
    }

    // MARK: - No change

    @Test func switchingToTheCurrentRuntimeChangesNothing() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        #expect(result == RuntimeSwitchResult(
            sessionID: f.session.id, runtime: .sdk, conversationID: "conv-1", changed: false))
        #expect(result.json["changed"] == .bool(false))
        #expect(result.json["terminal_id"] == nil)
        #expect(f.runtime.recorded.isEmpty)
        #expect(f.log.all.isEmpty)
        #expect(f.current.resumeByID == false)
    }

    // MARK: - SDK → terminal

    @Test func sdkToTerminalStopsTheRunnerThenOpensATerminalResumingById() async throws {
        let f = fixture(runtime: .sdk, mode: "acceptEdits")
        defer { cleanUp(f) }
        let shell = SessionTerminal(sessionID: f.session.id, name: "Shell", cwd: "/wt", isManaged: false)
        f.appState.terminals[f.session.id] = [shell]
        let hook = f.appState.hookState(for: f.session.id)
        hook.activityState = .done

        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)

        #expect(result.changed)
        #expect(result.runtime == .terminal)
        #expect(result.conversationID == "conv-1")
        let terminalID = try #require(result.terminalID)
        #expect(result.json["terminal_id"] == .string(terminalID.uuidString))
        #expect(result.json["agent_runtime"] == .string("terminal"))
        // The runner stopped (as a flip) before the terminal opened.
        #expect(f.log.all == ["status", "stop flipped", "open"])
        // Same conversation, now resumed by id, in the mode it ran in.
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.harnessConversationID == "conv-1")
        #expect(f.current.resumeByID)
        #expect(f.current.agentPermissionMode == "acceptEdits")
        #expect(f.stored?.agentRuntime == .terminal)
        #expect(f.stored?.resumeByID == true)
        // One managed terminal, launched by `launchAgent` on `.shellReady`; Shell kept.
        #expect(f.managed.map(\.id) == [terminalID])
        #expect(f.terminals.contains { $0.id == shell.id })
        #expect(f.appState.autoLaunchTerminals.contains(terminalID))
        #expect(f.appState.pendingLaunchCommands[terminalID] == nil)
        #expect(f.appState.terminalReadiness[terminalID] == .uninitialized)
        #expect(f.appState.activeTerminalID[f.session.id] == terminalID)
        #expect(f.store.data.terminals.contains { $0.id == terminalID && $0.isManaged })
        // Fresh hook state for the new agent.
        #expect(hook.activityState == .idle)
        #expect(hook.agentLaunchPending)
        // The launch that terminal gets resumes the same conversation.
        let launch = try #require(ClaudeCodeAgent().autoLaunchCommand(
            session: f.current, worktreePath: "/wt", remoteControlEnabled: false,
            autoPermissionMode: false, telemetryPort: nil))
        #expect(launch.contains("--resume 'conv-1' --permission-mode acceptEdits"))
        #expect(!launch.contains("--continue"))
    }

    @Test func sdkToTerminalWithNoStoredModeUsesTheWorkDefault() async throws {
        let f = fixture(runtime: .sdk, mode: nil)
        defer { cleanUp(f) }
        f.appState.coderViewAutoPermissionMode = false
        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        #expect(f.current.agentPermissionMode == "plan")
        #expect(f.stored?.agentPermissionMode == "plan")

        let g = fixture(runtime: .sdk, mode: nil)
        defer { cleanUp(g) }
        g.appState.coderViewAutoPermissionMode = true
        _ = try await g.service.setRuntime(sessionID: g.session.id, to: .terminal)
        #expect(g.current.agentPermissionMode == "auto")
    }

    @Test func midTurnSDKSessionIsRefusedWithoutForce() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.runtime.set(turnState: "running")
        await #expect(throws: RuntimeSwitchError.midTurn(name: "switchy", why: "a turn is running")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        #expect(f.runtime.recorded == ["status"])
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.managed.isEmpty)

        f.runtime.set(turnState: "idle", pending: ["req-1", "req-2"])
        await #expect(throws: RuntimeSwitchError.midTurn(name: "switchy", why: "it is waiting on 2 requests")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        #expect(f.current.agentRuntime == .sdk)
    }

    @Test func backgroundWorkIsMidTurnTooAndAForcedSwitchStillGoes() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        // The turn ended, and left a command and a subagent running (crow#1696).
        f.runtime.set(turnState: "idle", tasks: ["b1", "k1"])
        await #expect(throws: RuntimeSwitchError.midTurn(name: "switchy", why: "2 background tasks are still running")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        f.runtime.set(turnState: "idle", tasks: ["b1"])
        await #expect(throws: RuntimeSwitchError.midTurn(name: "switchy", why: "1 background task is still running")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        #expect(f.current.agentRuntime == .sdk)
        #expect(!f.runtime.recorded.contains { $0.hasPrefix("stop") })

        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal, force: true)
        #expect(result.changed)
        #expect(f.runtime.recorded.last == "stop flipped")
        #expect(f.current.agentRuntime == .terminal)
    }

    @Test func forceInterruptsTheTurnBeforeTheStop() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.runtime.set(turnState: "running")
        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal, force: true)
        #expect(result.changed)
        #expect(f.runtime.recorded == ["status", "interrupt", "stop flipped"])
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.managed.count == 1)
    }

    @Test func forceOnAnIdleSessionDoesNotInterrupt() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal, force: true)
        #expect(f.runtime.recorded == ["status", "stop flipped"])
    }

    @Test func aStopThatFailsChangesNothing() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.runtime.failStop("the runner didn't answer")
        await #expect(throws: RuntimeSwitchError.stopFailed("the runner didn't answer")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.current.resumeByID == false)
        #expect(f.managed.isEmpty)
    }

    @Test func noTerminalAfterTheStopSaysToRelaunch() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.host.tmuxUp = false
        do {
            _ = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
            Issue.record("expected an error")
        } catch let error as RuntimeSwitchError {
            guard case .terminalUnavailable = error else { Issue.record("\(error)"); return }
            #expect(error.localizedDescription.contains("crow relaunch-agent --session \(f.session.id.uuidString)"))
        }
        // The runner is stopped and the session is ready for `relaunch-agent`.
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID)
        #expect(f.managed.isEmpty)
        #expect(f.appState.autoLaunchTerminals.isEmpty)
        #expect(f.appState.terminalReadiness.isEmpty)
    }

    // MARK: - Terminal → SDK

    @Test func terminalToSDKClosesTheAgentPanesKeepsShellsAndStartsTheRunner() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        let (agent, shell) = addTerminals(f, panePID: 100)
        f.world.add(100, exitsAt: 0.3)
        f.world.add(101, parent: 100, exitsAt: 0.5)
        f.appState.pendingLaunchCommands[agent.id] = "claude"
        f.appState.remoteControlActiveTerminals.insert(agent.id)
        let hook = f.appState.hookState(for: f.session.id)
        hook.activityState = .done

        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        #expect(result == RuntimeSwitchResult(
            sessionID: f.session.id, runtime: .sdk, conversationID: "conv-1", changed: true))
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.current.harnessConversationID == "conv-1")
        #expect(f.current.resumeByID)
        #expect(f.stored?.agentRuntime == .sdk)
        #expect(f.host.destroyed == [agent.id])
        #expect(f.terminals.map(\.id) == [shell.id])
        #expect(f.appState.activeTerminalID[f.session.id] == shell.id)
        #expect(f.store.data.terminals.map(\.id) == [shell.id])
        #expect(f.appState.terminalReadiness[agent.id] == nil)
        #expect(f.appState.pendingLaunchCommands[agent.id] == nil)
        #expect(!f.appState.remoteControlActiveTerminals.contains(agent.id))
        #expect(f.runtime.recorded == ["start"])
        #expect(hook.activityState == .idle)
        #expect(f.world.killed.isEmpty)
    }

    /// The runner starts only once every process from the closed pane is gone.
    @Test func theRunnerStartsOnlyAfterTheTerminalAgentExited() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f, panePID: 200)
        f.world.add(200, exitsAt: 1.0)              // the pane's shell
        f.world.add(201, parent: 200, exitsAt: 3.0) // claude
        f.world.add(202, parent: 201, exitsAt: 2.5) // one of its tools
        let world = f.world
        nonisolated(unsafe) var seen: (time: TimeInterval, alive: Bool)?
        f.runtime.onStart = { seen = (world.time, world.anyAlive([200, 201, 202])) }

        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        let atStart = try #require(seen)
        #expect(atStart.alive == false)
        #expect(atStart.time >= 3.0)
        #expect(atStart.time < 3.5)
        #expect(f.world.killed.isEmpty)
        #expect(f.log.all == ["destroy Claude Code", "start"])
    }

    @Test func aProcessThatOutlivesTheWaitIsKilledBeforeTheRunnerStarts() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f, panePID: 300)
        f.world.add(300, exitsAt: 0.2)
        f.world.add(301, parent: 300, exitsAt: nil) // ignores the hangup
        let world = f.world
        nonisolated(unsafe) var seen: (time: TimeInterval, alive: Bool)?
        f.runtime.onStart = { seen = (world.time, world.anyAlive([300, 301])) }

        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        #expect(f.world.killed.map(\.pid) == [301])
        #expect(f.world.killed.map(\.signal) == [SIGKILL])
        let atStart = try #require(seen)
        #expect(atStart.alive == false)
        #expect(atStart.time >= 7.99)
        #expect(f.log.all == ["destroy Claude Code", "kill 301", "start"])
    }

    /// What the switch kills is the pane's process tree as it stands when the
    /// windows close. A job the agent detached earlier (`nohup … &` from a
    /// shell that has since exited) belongs to launchd by then, so the switch
    /// neither waits for it nor kills it; a child still under the agent is
    /// waited for and, if it outlives the wait, killed.
    @Test func aJobAlreadyDetachedFromThePaneIsLeftRunning() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f, panePID: 320)
        f.world.add(320, exitsAt: 0.2)               // the pane's claude
        f.world.add(321, parent: 1, exitsAt: nil)    // a dev server it detached
        f.world.add(322, parent: 320, exitsAt: nil)  // a tool still under it

        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        #expect(f.world.killed.map(\.pid) == [322])
        #expect(f.world.anyAlive([321]))
        #expect(!f.log.all.contains("kill 321"))
    }

    /// A pid the kernel hands to another process after ours exited is
    /// neither waited for nor signalled.
    @Test func aReusedPidIsNeitherWaitedForNorKilled() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f, panePID: 400)
        f.world.add(400, exitsAt: 0.1)
        f.world.add(401, parent: 400, started: 4010, exitsAt: 0.5, reusedBy: (at: 0.5, started: 9999))
        let world = f.world
        nonisolated(unsafe) var startedAt: TimeInterval?
        f.runtime.onStart = { startedAt = world.time }

        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        #expect(f.world.killed.isEmpty)
        #expect(f.world.startTime(401) == 9999)
        let at = try #require(startedAt)
        #expect(at >= 0.5)
        #expect(at < 1.0)
    }

    /// Fails closed: if tmux can't list the panes, Crow can't wait for the
    /// terminal agent, so nothing is torn down and the runner never starts.
    @Test func anUnreadableTmuxRefusesTheSwitchBeforeAnyTeardown() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f, panePID: 600)
        f.world.add(600, exitsAt: nil)
        f.host.paneCommands = nil

        await #expect(throws: RuntimeSwitchError.terminalUnreadable(name: "switchy")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.host.destroyed.isEmpty)
        #expect(f.runtime.recorded.isEmpty)
        #expect(f.managed.count == 1)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID == false)
        #expect(f.world.time >= 0.25) // it tried twice
    }

    @Test func aLiveAgentPaneWhosePidCantBeReadRefusesTheSwitch() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        let (agent, _) = addTerminals(f, panePID: 610)
        f.world.add(610, exitsAt: nil)
        f.host.panePIDs[agent.id] = nil // the window is there, its pid isn't

        await #expect(throws: RuntimeSwitchError.terminalUnreadable(name: "switchy")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.host.destroyed.isEmpty)
        #expect(f.runtime.recorded.isEmpty)
        #expect(f.current.agentRuntime == .terminal)
    }

    @Test func oneFailedPanePidReadIsRetriedAndTheAgentWaitedFor() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f, panePID: 620)
        f.world.add(620, exitsAt: 1.5)
        f.host.panePIDFailures = 1
        let world = f.world
        nonisolated(unsafe) var seen: (time: TimeInterval, alive: Bool)?
        f.runtime.onStart = { seen = (world.time, world.anyAlive([620])) }

        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        let atStart = try #require(seen)
        #expect(atStart.alive == false)
        #expect(atStart.time >= 1.5)
    }

    /// A managed terminal tmux lists no window for has nothing running in it.
    @Test func aManagedTerminalWithNoWindowHasNothingToWaitFor() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        let (agent, _) = addTerminals(f)
        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        #expect(f.host.destroyed == [agent.id])
        #expect(f.runtime.recorded == ["start"])
        #expect(f.world.time == 0)
    }

    @Test func aRunnerThatFailsToStartLeavesTheSessionOnItsTerminal() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        let (agent, shell) = addTerminals(f, panePID: nil)
        f.runtime.failStart("The SDK runtime can't run on this host.")

        await #expect(throws: RuntimeSwitchError.startFailed("The SDK runtime can't run on this host.")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        // Never with no agent: a fresh managed terminal resumes the same conversation.
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID)
        #expect(f.current.harnessConversationID == "conv-1")
        #expect(f.stored?.agentRuntime == .terminal)
        #expect(f.managed.count == 1)
        #expect(f.managed.first?.id != agent.id)
        #expect(f.terminals.contains { $0.id == shell.id })
        #expect(f.appState.autoLaunchTerminals.contains(f.managed[0].id))
        #expect(f.log.all == ["destroy Claude Code", "start", "open"])
    }

    /// crow#1677: an event store that won't open refuses the switch before
    /// the terminal's agent is touched, so the session never runs an agent
    /// nobody can see, and is never left half-converted.
    @Test func anEventStoreThatWontOpenRefusesTheSwitchBeforeAnyTeardown() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f, panePID: 630)
        f.world.add(630, exitsAt: nil)
        let why = "Crow couldn't open the SDK runtime's event store at /x/agent-runtime.sqlite (disk I/O error)."
        f.runtime.failEventStore(why)

        await #expect(throws: RuntimeSwitchError.eventStoreUnavailable(why)) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.host.destroyed.isEmpty)
        #expect(f.runtime.recorded.isEmpty)
        #expect(f.managed.count == 1)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID == false)
        #expect(f.stored?.agentRuntime == .terminal)
        #expect(f.world.anyAlive([630]))
        #expect(RuntimeSwitchError.eventStoreUnavailable(why).localizedDescription
            == why + " Nothing changed: the session stays on the terminal runtime.")
    }

    /// A switch that doesn't happen leaves the session's permission
    /// behaviour as it was. The runner stores the SDK's work default (`plan`)
    /// as it spawns; a terminal session that had no mode gets none back, so
    /// its relaunch still follows the global auto toggle.
    @Test func aFailedSwitchKeepsATerminalSessionsPermissionMode() async throws {
        let f = fixture(runtime: .terminal, mode: nil)
        defer { cleanUp(f) }
        addTerminals(f)
        let appState = f.appState
        let store = f.store
        let id = f.session.id
        f.runtime.onStart = {
            await MainActor.run {
                appState.sessions[0].agentPermissionMode = "plan"
                store.mutate { data in
                    if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                        data.sessions[i].agentPermissionMode = "plan"
                    }
                }
            }
        }
        f.runtime.failStart("no node")

        await #expect(throws: RuntimeSwitchError.startFailed("no node")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.agentPermissionMode == nil)
        #expect(f.stored?.agentPermissionMode == nil)
        #expect(f.current.resumeByID)
        let plain = try #require(ClaudeCodeAgent().autoLaunchCommand(
            session: f.current, worktreePath: "/wt", remoteControlEnabled: false,
            autoPermissionMode: false, telemetryPort: nil))
        #expect(plain.contains("--resume 'conv-1'"))
        #expect(!plain.contains("--permission-mode"))
        let auto = try #require(ClaudeCodeAgent().autoLaunchCommand(
            session: f.current, worktreePath: "/wt", remoteControlEnabled: false,
            autoPermissionMode: true, telemetryPort: nil))
        #expect(auto.contains("--resume 'conv-1' --permission-mode auto"))
    }

    @Test func aFailedSwitchKeepsAStoredPermissionMode() async throws {
        let f = fixture(runtime: .terminal, mode: "acceptEdits")
        defer { cleanUp(f) }
        addTerminals(f)
        let appState = f.appState
        f.runtime.onStart = { await MainActor.run { appState.sessions[0].agentPermissionMode = "plan" } }
        f.runtime.failStart("no node")
        await #expect(throws: RuntimeSwitchError.startFailed("no node")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.current.agentPermissionMode == "acceptEdits")
        #expect(f.stored?.agentPermissionMode == "acceptEdits")
    }

    @Test func aRunnerThatFailsAndNoTerminalSaysToRelaunch() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f)
        f.runtime.failStart("no node")
        f.host.tmuxUp = false
        do {
            _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
            Issue.record("expected an error")
        } catch let error as RuntimeSwitchError {
            guard case .terminalUnavailable = error else { Issue.record("\(error)"); return }
            #expect(error.localizedDescription.contains("no node"))
            #expect(error.localizedDescription.contains("crow relaunch-agent"))
        }
        #expect(f.current.agentRuntime == .terminal)
    }

    @Test func midTurnTerminalSessionIsRefusedWithoutForce() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        let (agent, _) = addTerminals(f, panePID: 500)
        f.world.add(500, exitsAt: 0.1)
        let hook = f.appState.hookState(for: f.session.id)

        hook.activityState = .working
        await #expect(throws: RuntimeSwitchError.midTurn(name: "switchy", why: "its agent is working")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        hook.activityState = .waiting
        hook.pendingNotification = HookNotification(message: "Allow?", notificationType: "permission_prompt")
        await #expect(throws: RuntimeSwitchError.midTurn(name: "switchy", why: "its agent is waiting for an answer")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        hook.activityState = .idle
        hook.pendingNotification = nil
        f.appState.terminalReadiness[agent.id] = .shellReady
        await #expect(throws: RuntimeSwitchError.midTurn(name: "switchy", why: "its agent is starting")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.host.destroyed.isEmpty)
        #expect(f.runtime.recorded.isEmpty)
        #expect(f.current.agentRuntime == .terminal)

        // --force switches anyway.
        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk, force: true)
        #expect(result.changed)
        #expect(f.host.destroyed == [agent.id])
        #expect(f.current.agentRuntime == .sdk)
    }

    // MARK: - Refusals

    @Test func toSDKIsRefusedWhileTheFlagIsOff() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f)
        f.host.flag = false
        await #expect(throws: RuntimeSwitchError.flagOff) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.host.destroyed.isEmpty)
        #expect(f.runtime.recorded.isEmpty)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID == false)
    }

    @Test func toTerminalStillWorksWhileTheFlagIsOff() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.host.flag = false
        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        #expect(result.changed)
    }

    @Test func nonWorkAndNonClaudeSessionsAreRefused() async throws {
        let job = fixture(runtime: .terminal, kind: .job)
        defer { cleanUp(job) }
        await #expect(throws: RuntimeSwitchError.notWorkSession(name: "switchy", kind: "job")) {
            try await job.service.setRuntime(sessionID: job.session.id, to: .sdk)
        }
        let cursor = fixture(runtime: .terminal, agent: .cursor)
        defer { cleanUp(cursor) }
        await #expect(throws: RuntimeSwitchError.notClaude(name: "switchy", agent: "cursor")) {
            try await cursor.service.setRuntime(sessionID: cursor.session.id, to: .sdk)
        }
        let cursorReview = fixture(runtime: .terminal, kind: .review, agent: .cursor)
        defer { cleanUp(cursorReview) }
        await #expect(throws: RuntimeSwitchError.notClaude(name: "switchy", agent: "cursor")) {
            try await cursorReview.service.setRuntime(sessionID: cursorReview.session.id, to: .sdk)
        }
        #expect(job.current.agentRuntime == .terminal)
        #expect(cursor.current.agentRuntime == .terminal)
        #expect(cursorReview.current.agentRuntime == .terminal)
    }

    // MARK: - Reviews (crow#1635)

    /// D6 for a review: the clone is made safe (re-strip, bundled
    /// settings.json, Crow's hooks) before the runner stops, and again right
    /// before the terminal opens, which resumes the same conversation by id.
    @Test func anSDKReviewFlipsBackAfterItsCloneIsMadeSafe() async throws {
        let f = fixture(runtime: .sdk, kind: .review, mode: "auto")
        defer { cleanUp(f) }
        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        #expect(result.changed)
        #expect(result.conversationID == "conv-1")
        #expect(result.terminalID != nil)
        #expect(f.log.all == ["status", "review prep clone", "stop flipped", "review prep clone", "open"])
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID)
        #expect(f.current.agentPermissionMode == "auto")
    }

    /// A clone that can't be made safe is refused before anything changes:
    /// the runner keeps running and the session stays on the SDK.
    @Test func anSDKReviewWhoseCloneCantBeMadeSafeStaysOnTheSDK() async throws {
        let f = fixture(runtime: .sdk, kind: .review, mode: "auto")
        defer { cleanUp(f) }
        f.host.reviewPrepFailure = "Refusing to re-strip: .claude is a symlink"
        await #expect(throws: RuntimeSwitchError.reviewCloneUnsafe(
            name: "switchy", why: "Refusing to re-strip: .claude is a symlink")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        #expect(!f.runtime.recorded.contains { $0.hasPrefix("stop") })
        #expect(!f.log.all.contains("open"))
        #expect(f.current.agentRuntime == .sdk)
    }

    /// The crash-loop fallback brings a review back in a terminal too, after
    /// the same prep; a work session's never runs it.
    @Test func theFallbackOpensAReviewsTerminalAfterThePrep() async throws {
        let review = fixture(runtime: .sdk, kind: .review, mode: "auto")
        defer { cleanUp(review) }
        review.service.fallBackToTerminalRuntime(sessionID: review.session.id)
        #expect(review.log.all == ["review prep clone", "open"])
        #expect(review.current.agentRuntime == .terminal)

        let work = fixture(runtime: .sdk)
        defer { cleanUp(work) }
        work.service.fallBackToTerminalRuntime(sessionID: work.session.id)
        #expect(work.log.all == ["open"])
    }

    /// The crash-loop fallback never puts a review whose clone can't be made
    /// safe on the terminal runtime: it stays on the SDK, stopped, and the
    /// fallback says why for the supervisor's notice.
    @Test func theFallbackLeavesAnUnsafeReviewOnTheSDK() async throws {
        let f = fixture(runtime: .sdk, kind: .review, mode: "auto")
        defer { cleanUp(f) }
        f.host.reviewPrepFailure = "Refusing to re-strip: .claude is a symlink"
        let stayed = try #require(f.service.fallBackToTerminalRuntime(sessionID: f.session.id))
        #expect(stayed.contains(".claude is a symlink"))
        #expect(stayed.contains("crow set-runtime --session \(f.session.id.uuidString) terminal"))
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.stored?.agentRuntime == .sdk)
        #expect(!f.log.all.contains("open"))

        // A closed review takes the same prep, though nothing opens for it.
        f.appState.sessions[0].status = .completed
        #expect(f.service.fallBackToTerminalRuntime(sessionID: f.session.id) != nil)
        #expect(f.current.agentRuntime == .sdk)
        f.host.reviewPrepFailure = nil
        #expect(f.service.fallBackToTerminalRuntime(sessionID: f.session.id) == nil)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.managed.isEmpty)
    }

    /// `handoff-agent` on an SDK review makes its clone safe while the runner
    /// still runs: a clone that can't be refuses the handoff, nothing stopped.
    @Test func aHandoffOfAnUnsafeReviewStopsNothing() async throws {
        let f = fixture(runtime: .sdk, kind: .review, mode: "auto")
        defer { cleanUp(f) }
        f.host.reviewPrepFailure = "Refusing to re-strip: .claude is a symlink"
        await #expect(throws: RuntimeSwitchError.reviewCloneUnsafe(
            name: "switchy", why: "Refusing to re-strip: .claude is a symlink")) {
            try await f.service.runtimeSwitch.leaveSDKForHandoff(sessionID: f.session.id)
        }
        #expect(f.runtime.recorded.isEmpty)
        #expect(f.current.agentRuntime == .sdk)

        f.host.reviewPrepFailure = nil
        try await f.service.runtimeSwitch.leaveSDKForHandoff(sessionID: f.session.id)
        #expect(f.log.all.suffix(4) == ["review prep clone", "status", "stop flipped", "review prep clone"])
        #expect(f.current.agentRuntime == .terminal)
    }

    /// A terminal review moves to the SDK the way a work session does: its
    /// agent terminal closes, then the runner resumes the conversation.
    @Test func aTerminalReviewMovesToTheSDK() async throws {
        let f = fixture(runtime: .terminal, kind: .review, mode: nil)
        defer { cleanUp(f) }
        addTerminals(f)
        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        #expect(result.changed)
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.runtime.recorded.contains("start"))
        #expect(!f.log.all.contains { $0.hasPrefix("review prep") }, "nothing in the clone is loaded on the SDK")
    }

    // MARK: - Managers (crow#1634)

    /// A Manager's agent pane (not managed: its command is the agent) and a
    /// Shell tab, under a temp development root.
    @discardableResult
    private func addManagerTerminals(_ f: Fixture, panePID: Int32) -> (agent: SessionTerminal, shell: SessionTerminal) {
        let devRoot = f.root.appendingPathComponent("devroot").path
        f.service.managerDevRoot = { devRoot }
        let folder = f.root.appendingPathComponent("manager").path
        let agent = SessionTerminal(sessionID: f.session.id, name: "Manager 2", cwd: folder, command: "claude")
        let shell = SessionTerminal(sessionID: f.session.id, name: "Shell", cwd: folder)
        f.appState.terminals[f.session.id] = [agent, shell]
        f.appState.terminalReadiness[agent.id] = .agentLaunched
        f.appState.activeTerminalID[f.session.id] = agent.id
        f.store.mutate { data in data.terminals = [agent, shell] }
        f.host.panePIDs[agent.id] = panePID
        f.host.paneCommands?[agent.id] = "claude"
        return (agent, shell)
    }

    @Test func aManagerMovesToTheSDKClosingItsAgentPaneAndKeepingShells() async throws {
        let f = fixture(runtime: .terminal, kind: .manager)
        defer { cleanUp(f) }
        let (agent, shell) = addManagerTerminals(f, panePID: 300)
        f.world.add(300, exitsAt: 0.3)
        f.appState.hookState(for: f.session.id).activityState = .done

        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        #expect(result.changed)
        #expect(result.conversationID == "conv-1")
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.current.resumeByID)
        #expect(f.host.destroyed == [agent.id])
        #expect(f.terminals.map(\.id) == [shell.id])
        #expect(f.store.data.terminals.map(\.id) == [shell.id])
        #expect(f.runtime.recorded == ["start"])
        #expect(f.world.killed.isEmpty)
    }

    /// Temp roots for the real transcript lookup, so a test can check the
    /// switch's live port without reading `~/.claude` (ADR 0012).
    private func transcriptRoots(_ f: Fixture) -> HarnessTranscriptLocator.Roots {
        let base = f.root.appendingPathComponent("harness-logs")
        return HarnessTranscriptLocator.Roots(
            claudeProjectsDir: base.appendingPathComponent("claude").path,
            grokSessionsDir: base.appendingPathComponent("grok").path,
            codexSessionsDir: base.appendingPathComponent("codex").path,
            antigravityBrainDir: base.appendingPathComponent("agy").path,
            museSessionsDir: base.appendingPathComponent("muse").path)
    }

    /// The switch's live port (`Ports.live`), over `roots`.
    private func useRealTranscriptLookup(_ f: Fixture, roots: HarnessTranscriptLocator.Roots) {
        f.service.runtimeSwitch.ports.transcriptExists = { id, cwd in
            HarnessTranscriptLocator.path(kind: .claudeCode, conversationID: id, cwd: cwd, roots: roots) != nil
        }
    }

    /// crow#1348: once the rebuild has moved the primary Manager to the
    /// development root, its pane and its runner are both there, but its
    /// conversation's transcript is still under the folder it ran in. Claude
    /// Code resumed the id from the root and kept appending to that file
    /// (measured on 2.1.341). The switch's lookup finds it there by id.
    @Test func aMovedPrimaryManagerMovesToTheSDKWithItsTranscriptUnderTheOldFolder() async throws {
        let f = fixture(runtime: .terminal, kind: .manager, id: AppState.managerSessionID)
        defer { cleanUp(f) }
        let (agent, shell) = addManagerTerminals(f, panePID: 320)
        let oldFolder = agent.cwd
        let devRoot = f.root.appendingPathComponent("devroot").path
        // As the rebuild's refresh leaves it (`relocateManagerCwd`).
        var moved = agent
        moved.cwd = devRoot
        moved.tmuxBinding = nil
        f.appState.terminals[f.session.id] = [moved, shell]
        f.store.mutate { data in data.terminals = [moved, shell] }
        f.world.add(320, exitsAt: 0.3)
        f.appState.hookState(for: f.session.id).activityState = .done
        let roots = transcriptRoots(f)
        let transcript = URL(fileURLWithPath: roots.claudeProjectsDir)
            .appendingPathComponent(AgentLogSource.posixPathSlug(oldFolder))
            .appendingPathComponent("conv-1.jsonl")
        try FileManager.default.createDirectory(
            at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{}\n".write(to: transcript, atomically: true, encoding: .utf8)
        useRealTranscriptLookup(f, roots: roots)
        #expect(f.service.managerRuntimeCwd(f.current) == devRoot)

        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        #expect(result.changed)
        #expect(result.conversationID == "conv-1")
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.terminals.map(\.id) == [shell.id])
        #expect(f.runtime.recorded == ["start"])
    }

    @Test func thePrimaryManagerWithNoTranscriptAnywhereIsRefused() async throws {
        let f = fixture(runtime: .terminal, kind: .manager, id: AppState.managerSessionID)
        defer { cleanUp(f) }
        addManagerTerminals(f, panePID: 330)
        f.world.add(330, exitsAt: 0.3)
        f.appState.hookState(for: f.session.id).activityState = .done
        // Another conversation's transcript is on disk, not this one's.
        let roots = transcriptRoots(f)
        let other = URL(fileURLWithPath: roots.claudeProjectsDir)
            .appendingPathComponent("-somewhere-else").appendingPathComponent("conv-2.jsonl")
        try FileManager.default.createDirectory(
            at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{}\n".write(to: other, atomically: true, encoding: .utf8)
        useRealTranscriptLookup(f, roots: roots)
        await #expect(throws: RuntimeSwitchError.noTranscript(name: "switchy", conversationID: "conv-1")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.runtime.recorded.isEmpty)
    }

    @Test func aBusyManagerIsRefusedWithoutForce() async throws {
        let f = fixture(runtime: .terminal, kind: .manager)
        defer { cleanUp(f) }
        let (agent, _) = addManagerTerminals(f, panePID: 310)
        f.world.add(310, exitsAt: nil)
        f.appState.hookState(for: f.session.id).activityState = .working
        await #expect(throws: RuntimeSwitchError.self) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.host.destroyed.isEmpty)
        #expect(f.terminals.contains { $0.id == agent.id })
        #expect(f.runtime.recorded.isEmpty)
    }

    @Test func aManagerOnAnotherAgentIsRefused() async throws {
        let f = fixture(runtime: .terminal, kind: .manager, agent: .codex)
        defer { cleanUp(f) }
        await #expect(throws: RuntimeSwitchError.notClaude(name: "switchy", agent: "codex")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.current.agentRuntime == .terminal)
        // A Codex work session can start on the SDK (crow#1872): the refusal
        // is about switching, not about what the SDK runs.
        #expect(RuntimeSwitchError.notClaude(name: "switchy", agent: "codex").errorDescription
            == "Only Claude Code sessions switch runtimes in this release; switchy uses codex.")
    }

    @Test func theFlagOffReconcilerCoversAClosedSDKManager() async throws {
        // A completed Manager opens nothing: it just moves (no terminal, no
        // trust write), as a completed work session does.
        let f = fixture(runtime: .sdk, kind: .manager)
        defer { cleanUp(f) }
        f.service.managerDevRoot = { f.root.appendingPathComponent("devroot").path }
        if let i = f.appState.sessions.firstIndex(where: { $0.id == f.session.id }) {
            f.appState.sessions[i].status = .completed
        }
        f.host.flag = false
        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.terminals.isEmpty)
    }

    @Test func aSessionWithNoConversationOrTranscriptIsRefused() async throws {
        let none = fixture(runtime: .sdk, conversation: nil)
        defer { cleanUp(none) }
        await #expect(throws: RuntimeSwitchError.noConversation(name: "switchy")) {
            try await none.service.setRuntime(sessionID: none.session.id, to: .terminal)
        }
        #expect(none.runtime.recorded.isEmpty)

        let missing = fixture(runtime: .terminal, conversation: "conv-gone")
        defer { cleanUp(missing) }
        addTerminals(missing)
        await #expect(throws: RuntimeSwitchError.noTranscript(name: "switchy", conversationID: "conv-gone")) {
            try await missing.service.setRuntime(sessionID: missing.session.id, to: .sdk)
        }
        #expect(missing.host.destroyed.isEmpty)
        #expect(missing.current.agentRuntime == .terminal)
    }

    @Test func closedSessionsAndUnknownSessionsAreRefused() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        f.appState.sessions[0].status = .completed
        await #expect(throws: RuntimeSwitchError.sessionClosed(name: "switchy", status: "completed")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        await #expect(throws: RuntimeSwitchError.sessionNotFound) {
            try await f.service.setRuntime(sessionID: UUID(), to: .sdk)
        }
    }

    @Test func noRuntimeSupervisorIsRefused() async throws {
        let f = fixture(runtime: .sdk, withRuntime: false)
        defer { cleanUp(f) }
        await #expect(throws: RuntimeSwitchError.runtimeUnavailable) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        #expect(f.current.agentRuntime == .sdk)
    }

    /// The refusals run again after the mid-turn check's await: whatever
    /// changed meanwhile is refused cleanly, before anything stops.
    @Test func whatChangesDuringTheMidTurnCheckIsRefusedBeforeAnythingStops() async throws {
        let lost = fixture(runtime: .sdk)
        defer { cleanUp(lost) }
        let lostState = lost.appState
        lost.runtime.onStatus = { await MainActor.run { lostState.sessions[0].harnessConversationID = nil } }
        await #expect(throws: RuntimeSwitchError.noConversation(name: "switchy")) {
            try await lost.service.setRuntime(sessionID: lost.session.id, to: .terminal)
        }
        #expect(lost.runtime.recorded == ["status"])
        #expect(lost.current.agentRuntime == .sdk)
        #expect(lost.managed.isEmpty)

        let handedOff = fixture(runtime: .sdk)
        defer { cleanUp(handedOff) }
        let handedOffState = handedOff.appState
        handedOff.runtime.onStatus = { await MainActor.run { handedOffState.sessions[0].agentKind = .cursor } }
        await #expect(throws: RuntimeSwitchError.notClaude(name: "switchy", agent: "cursor")) {
            try await handedOff.service.setRuntime(sessionID: handedOff.session.id, to: .terminal)
        }
        #expect(handedOff.runtime.recorded == ["status"])
    }

    @Test func theMidTurnRefusalNamesForceForTheWebRetry() {
        let message = RuntimeSwitchError.midTurn(name: "s", why: "a turn is running").localizedDescription
        #expect(message.contains("mid-turn"))
        #expect(message.contains("--force"))
    }

    /// The runner's derived status (crow#1621) doesn't outlive the move: the
    /// terminal agent's hooks report from then on, and a late retire by the
    /// status publisher would reset their activity to idle.
    @Test func movingToTheTerminalDropsTheRunnersDerivedStatus() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        let hook = f.appState.hookState(for: f.session.id)
        hook.runtimeStatus = RuntimeSessionStatus(runner: .live, activity: .working, agentState: .working)
        hook.activityState = .working
        hook.usageLimit = AgentUsageLimit(detectedAt: f.world.now, source: .runtime)

        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)

        #expect(f.current.agentRuntime == .terminal)
        #expect(hook.runtimeStatus == nil)
        #expect(hook.usageLimit == nil)
        #expect(hook.activityState == .idle)
    }

    /// One behaviour for a closed session on every path onto the terminal:
    /// it moves, and nothing launches an agent for it.
    @Test func aClosedSDKSessionMovesToTheTerminalWithoutOne() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.appState.sessions[0].status = .completed
        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        #expect(result.changed)
        #expect(result.terminalID == nil)
        #expect(f.runtime.recorded.contains("stop flipped"))
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID)
        #expect(f.managed.isEmpty)
        #expect(!f.log.all.contains("open"))
    }

    // MARK: - No terminal agent beside the runner

    /// After a switch to the SDK the session has no agent terminal, and the
    /// web's empty pane used to offer "Relaunch agent". A relaunch would run
    /// `claude --resume <id>` beside the runner, on the same transcript.
    @Test func relaunchIsRefusedForASessionOnTheSDKRuntime() async throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        addTerminals(f, panePID: 700)
        f.world.add(700, exitsAt: 0.5)
        _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        #expect(f.managed.isEmpty)
        let opened = f.log.all.filter { $0 == "open" }.count

        do {
            _ = try f.service.relaunchSessionAgent(sessionID: f.session.id, devRoot: f.root.path)
            Issue.record("relaunch-agent opened a terminal agent beside the SDK runner")
        } catch let RPCError.invalidParams(message) {
            #expect(message.contains("runs on the SDK runtime"))
            #expect(message.contains("crow start-agent --session \(f.session.id.uuidString)"))
            #expect(message.contains("crow set-runtime --session \(f.session.id.uuidString) terminal"))
        }
        #expect(f.managed.isEmpty)
        #expect(f.log.all.filter { $0 == "open" }.count == opened)
        #expect(f.appState.autoLaunchTerminals.isEmpty)
        #expect(f.appState.terminalReadiness.isEmpty)
        #expect(f.current.agentRuntime == .sdk)
    }

    /// The control: the same fixture relaunches a terminal session, so the
    /// refusal above is the runtime's doing.
    @Test func relaunchStillOpensATerminalForATerminalSession() throws {
        let f = fixture(runtime: .terminal)
        defer { cleanUp(f) }
        let id = try f.service.relaunchSessionAgent(sessionID: f.session.id, devRoot: f.root.path)
        #expect(f.managed.map(\.id) == [id])
        #expect(f.log.all.contains("open"))
    }

    // MARK: - Crash-loop fallback (#1618)

    @Test func theFallbackEndsWithOneManagedTerminalResumingById() async throws {
        let f = fixture(runtime: .sdk, mode: "plan")
        defer { cleanUp(f) }
        // The supervisor already stopped the runner and calls the fallback.
        f.service.fallBackToTerminalRuntime(sessionID: f.session.id)
        // A second call (or a switch's rollback landing too) opens nothing more.
        f.service.fallBackToTerminalRuntime(sessionID: f.session.id)

        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID)
        #expect(f.stored?.resumeByID == true)
        #expect(f.managed.count == 1)
        let terminal = try #require(f.managed.first)
        #expect(f.appState.autoLaunchTerminals.contains(terminal.id))
        let launch = try #require(ClaudeCodeAgent().autoLaunchCommand(
            session: f.current, worktreePath: "/wt", remoteControlEnabled: false,
            autoPermissionMode: false, telemetryPort: nil))
        #expect(launch.contains("--resume 'conv-1' --permission-mode plan"))
        #expect(!launch.contains("--continue"))
        #expect(f.runtime.recorded.isEmpty)
    }

    @Test func theFallbackOfAClosedSessionOpensNothing() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.appState.sessions[0].status = .archived
        f.service.fallBackToTerminalRuntime(sessionID: f.session.id)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.managed.isEmpty)
    }

    // MARK: - handoff-agent on an SDK session

    @Test func leavingTheSDKForAHandoffStopsTheRunnerAndOpensNoTerminal() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.runtime.set(turnState: "running")
        try await f.service.runtimeSwitch.leaveSDKForHandoff(sessionID: f.session.id)
        #expect(f.runtime.recorded == ["status", "interrupt", "stop flipped"])
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID)
        #expect(f.managed.isEmpty)
    }

    // MARK: - Flag off

    @Test func flagOffMovesAnIdleSessionNowAndABusyOneWhenItsTurnEnds() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.host.flag = false
        f.runtime.set(turnState: "running")

        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.service.runtimeSwitch.waitingForIdle == [f.session.id])
        #expect(!f.runtime.recorded.contains { $0.hasPrefix("stop") })

        // A status change while still busy: still waiting.
        await f.service.agentRunnerStatusChanged(sessionID: f.session.id)
        #expect(f.current.agentRuntime == .sdk)

        // The turn ends.
        f.runtime.set(turnState: "idle")
        await f.service.agentRunnerStatusChanged(sessionID: f.session.id)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID)
        #expect(f.managed.count == 1)
        #expect(f.service.runtimeSwitch.waitingForIdle.isEmpty)
        #expect(f.runtime.recorded.contains("stop flipped"))
        #expect(!f.runtime.recorded.contains("interrupt"))
    }

    @Test func flagOffWaitsForBackgroundWorkToEnd() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.host.flag = false
        f.runtime.set(turnState: "idle", tasks: ["b1"])
        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.service.runtimeSwitch.waitingForIdle == [f.session.id])
        #expect(!f.runtime.recorded.contains { $0.hasPrefix("stop") })

        f.runtime.set(turnState: "idle")
        await f.service.agentRunnerStatusChanged(sessionID: f.session.id)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.service.runtimeSwitch.waitingForIdle.isEmpty)
        #expect(!f.runtime.recorded.contains("interrupt"))
    }

    @Test func flagOffMovesAnIdleSessionAtOnce() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.host.flag = false
        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.managed.count == 1)
        #expect(f.service.runtimeSwitch.waitingForIdle.isEmpty)
    }

    /// A runner that won't stop leaves the session on the SDK with the flag
    /// off: the operator hears once, and the next status change retries.
    @Test func flagOffWithARunnerThatWontStopTellsTheOperatorAndRetries() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.host.flag = false
        f.runtime.failStop("the runner didn't answer")

        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.service.runtimeSwitch.waitingForIdle == [f.session.id])
        #expect(f.host.problems.count == 1)
        #expect(f.host.problems.first?.0 == f.session.id)
        #expect(f.host.problems.first?.1.contains("the runner didn't answer") == true)

        // Still failing: retried, not reported again.
        await f.service.agentRunnerStatusChanged(sessionID: f.session.id)
        #expect(f.host.problems.count == 1)
        #expect(f.current.agentRuntime == .sdk)

        f.runtime.stopWorks()
        await f.service.agentRunnerStatusChanged(sessionID: f.session.id)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.managed.count == 1)
        #expect(f.service.runtimeSwitch.waitingForIdle.isEmpty)
    }

    @Test func flagOffWithNoTerminalTellsTheOperatorToRelaunch() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.host.flag = false
        f.host.tmuxUp = false
        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.managed.isEmpty)
        #expect(f.host.problems.count == 1)
        #expect(f.host.problems.first?.1.contains("crow relaunch-agent --session \(f.session.id.uuidString)") == true)

        // The advice works: the session is on the terminal runtime now.
        f.host.tmuxUp = true
        _ = try f.service.relaunchSessionAgent(sessionID: f.session.id, devRoot: f.root.path)
        #expect(f.managed.count == 1)
    }

    /// The flag-off reconciler never moves a review whose clone can't be
    /// made safe onto the terminal runtime (crow#1635), on any of its paths:
    /// the switch, the stopped move it falls back to, or a closed review. The
    /// review keeps its runner on the SDK, the operator hears once, and the
    /// next status change retries.
    @Test func flagOffLeavesAnUnsafeReviewOnTheSDKAndTellsTheOperator() async throws {
        let f = fixture(runtime: .sdk, kind: .review, mode: "auto")
        defer { cleanUp(f) }
        f.host.flag = false
        f.host.reviewPrepFailure = "Refusing to re-strip: .claude is a symlink"

        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .sdk)
        #expect(!f.runtime.recorded.contains { $0.hasPrefix("stop") }, "the runner keeps the review")
        #expect(f.service.runtimeSwitch.waitingForIdle == [f.session.id])
        #expect(f.host.problems.count == 1)
        #expect(f.host.problems.first?.1.contains(".claude is a symlink") == true)
        #expect(f.host.problems.first?.1.contains("stays on the SDK runtime") == true)

        // Still unsafe: retried, not reported again.
        await f.service.agentRunnerStatusChanged(sessionID: f.session.id)
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.host.problems.count == 1)

        // Fixed: the next status change moves it, after the prep.
        f.host.reviewPrepFailure = nil
        await f.service.agentRunnerStatusChanged(sessionID: f.session.id)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.managed.count == 1)
        #expect(f.log.all.suffix(4) == ["review prep clone", "stop flipped", "review prep clone", "open"])
        #expect(f.service.runtimeSwitch.waitingForIdle.isEmpty)
    }

    @Test func flagOffLeavesAnUnsafeReviewWithNothingToResumeOnTheSDK() async throws {
        // No conversation: the switch is refused, and the reconciler's
        // stopped move runs the prep before it stops anything.
        let fresh = fixture(runtime: .sdk, kind: .review, conversation: nil, mode: "auto")
        defer { cleanUp(fresh) }
        fresh.host.flag = false
        fresh.host.reviewPrepFailure = "Refusing to re-strip: .claude is a symlink"
        await fresh.service.reconcileSDKRuntimeFlag()
        #expect(fresh.current.agentRuntime == .sdk)
        #expect(!fresh.runtime.recorded.contains { $0.hasPrefix("stop") })
        #expect(fresh.host.problems.count == 1)

        // A closed review: moved with no terminal, once its clone is safe.
        let closed = fixture(runtime: .sdk, kind: .review, mode: "auto")
        defer { cleanUp(closed) }
        closed.appState.sessions[0].status = .archived
        closed.host.flag = false
        closed.host.reviewPrepFailure = "Refusing to re-strip: .claude is a symlink"
        await closed.service.reconcileSDKRuntimeFlag()
        #expect(closed.current.agentRuntime == .sdk)
        #expect(!closed.runtime.recorded.contains { $0.hasPrefix("stop") })
        #expect(closed.host.problems.count == 1)

        closed.host.reviewPrepFailure = nil
        await closed.service.reconcileSDKRuntimeFlag()
        #expect(closed.current.agentRuntime == .terminal)
        #expect(closed.runtime.recorded.contains("stop flipped"))
        #expect(closed.managed.isEmpty)
    }

    @Test func flagOnLeavesSDKSessionsAlone() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.runtime.recorded.isEmpty)
    }

    @Test func flagOffWithNothingToResumeStopsAndMovesWithoutATerminal() async throws {
        let f = fixture(runtime: .sdk, conversation: nil)
        defer { cleanUp(f) }
        f.host.flag = false
        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.managed.isEmpty)
        #expect(f.runtime.recorded.contains("stop flipped"))
    }

    @Test func flagTurnedBackOnStopsWaiting() async throws {
        let f = fixture(runtime: .sdk)
        defer { cleanUp(f) }
        f.host.flag = false
        f.runtime.set(turnState: "running")
        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.service.runtimeSwitch.waitingForIdle == [f.session.id])
        f.host.flag = true
        f.runtime.set(turnState: "idle")
        await f.service.agentRunnerStatusChanged(sessionID: f.session.id)
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.service.runtimeSwitch.waitingForIdle.isEmpty)
    }

    // MARK: - Shared lists

    @Test func resumablePermissionModesMatchTheSDKRuntimes() {
        #expect(ClaudeLaunchArgs.resumablePermissionModes == AgentRuntimePermissionMode.all)
    }
}
