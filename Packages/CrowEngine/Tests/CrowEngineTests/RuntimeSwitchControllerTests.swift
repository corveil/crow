import Foundation
import Testing
import CrowClaude
import CrowCodex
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
        /// Each Codex thread's rollout `session_meta` (crow#1874), and the
        /// provider the session's Codex runs under on either runtime.
        var codexThreads: [String: CodexRolloutMeta] = [:]
        /// Threads Codex archived: their rollout is in `archived_sessions`.
        var codexArchived: [String: CodexRolloutMeta] = [:]
        var codexProvider = "openai"
        /// The harness each transcript lookup asked for.
        var transcriptAgents: [AgentKind] = []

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
        if agent == .codex, let conversation {
            // A root thread this worktree recorded under the session's provider.
            host.codexThreads[conversation] = CodexRolloutMeta(
                id: conversation, cwd: worktree.path, modelProvider: host.codexProvider, isSubagent: false, createdAt: nil)
            host.transcripts.insert(conversation)
        }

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
            transcriptExists: { agent, id, _ in
                host.transcriptAgents.append(agent)
                return host.transcripts.contains(id)
            },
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
            },
            codexRollout: { host.codexThreads[$0] },
            codexArchivedRollout: { host.codexArchived[$0] },
            codexProvider: { _, _ in host.codexProvider })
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
        await #expect(throws: RuntimeSwitchError.agentNotSwitchable(name: "switchy", agent: "cursor")) {
            try await cursor.service.setRuntime(sessionID: cursor.session.id, to: .sdk)
        }
        let cursorReview = fixture(runtime: .terminal, kind: .review, agent: .cursor)
        defer { cleanUp(cursorReview) }
        await #expect(throws: RuntimeSwitchError.agentNotSwitchable(name: "switchy", agent: "cursor")) {
            try await cursorReview.service.setRuntime(sessionID: cursorReview.session.id, to: .sdk)
        }
        #expect(job.current.agentRuntime == .terminal)
        #expect(cursor.current.agentRuntime == .terminal)
        #expect(cursorReview.current.agentRuntime == .terminal)
    }

    // MARK: - Codex (crow#1874)

    /// A Codex thread id (`session_meta.payload.id`, a UUIDv7).
    private let codexThread = "019f3b2a-0000-7000-8000-0000000000aa"

    /// Write `id`'s rollout under `sessionsDir`, as Codex lays it out:
    /// `YYYY/MM/DD/rollout-<ts>-<id>.jsonl`, its first line the `session_meta`.
    /// `archived`: directly in `sessionsDir`, as Codex keeps an archived
    /// thread's rollout in `archived_sessions` (0.171.0, probed).
    private func writeCodexRollout(
        _ id: String, sessionsDir: String, cwd: String, provider: String, source: String = "cli",
        archived: Bool = false
    ) throws {
        let base = URL(fileURLWithPath: sessionsDir, isDirectory: true)
        let day = archived ? base : base.appendingPathComponent("2026/12/22", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let meta: [String: Any] = [
            "type": "session_meta",
            "payload": [
                "id": id, "timestamp": "2026-12-22T10:00:00.000Z", "cwd": cwd, "originator": "codex_cli_rs",
                "cli_version": "0.171.0", "source": source, "thread_source": "user", "model_provider": provider,
            ],
        ]
        var line = try JSONSerialization.data(withJSONObject: meta)
        line.append(contentsOf: Array("\n".utf8))
        try line.write(to: day.appendingPathComponent("rollout-2026-12-22T10-00-00-\(id).jsonl"))
    }

    /// Terminal to SDK: the Codex TUI's pane closes and its processes exit
    /// before the runner starts, which resumes the same thread by id.
    @Test func aCodexWorkSessionMovesToTheSDKOnItsThread() async throws {
        let f = fixture(runtime: .terminal, agent: .codex, conversation: codexThread, mode: nil)
        defer { cleanUp(f) }
        let (agent, shell) = addTerminals(f, panePID: 200)
        f.host.paneCommands?[agent.id] = "codex"
        f.world.add(200, exitsAt: 0.2)
        f.world.add(201, parent: 200, exitsAt: 0.4)
        f.runtime.onStart = { [world = f.world] in
            #expect(!world.anyAlive([200, 201]), "the runner starts once the TUI is gone")
        }

        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        #expect(result == RuntimeSwitchResult(
            sessionID: f.session.id, runtime: .sdk, conversationID: codexThread, changed: true))
        #expect(f.host.transcriptAgents == [.codex, .codex], "Codex's rollout, not a Claude transcript")
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.current.harnessConversationID == codexThread)
        #expect(f.current.resumeByID)
        #expect(f.host.destroyed == [agent.id])
        #expect(f.terminals.map(\.id) == [shell.id])
        #expect(f.runtime.recorded == ["start"])
        #expect(f.world.killed.isEmpty)
    }

    /// SDK to terminal: the runner stops first, then a managed terminal opens
    /// whose Codex launch resumes the thread the switch checked, read from the
    /// same rollout, unrouted and through the gateway.
    @Test func aCodexSDKSessionMovesToATerminalThatResumesItsThread() async throws {
        for routed in [false, true] {
            let f = fixture(runtime: .sdk, agent: .codex, conversation: codexThread, mode: "default")
            defer { cleanUp(f) }
            let roots = transcriptRoots(f)
            let worktree = try #require(f.appState.primaryWorktree(for: f.session.id)?.worktreePath)
            let provider = routed ? CodexGatewayArgs.providerID : "openai"
            f.host.transcripts = []
            useRealTranscriptLookup(f, roots: roots)
            f.service.runtimeSwitch.ports.codexRollout = { id in
                CodexSessionThread.meta(conversationID: id, sessionsDir: roots.codexSessionsDir)
            }
            f.host.codexProvider = provider
            try writeCodexRollout(codexThread, sessionsDir: roots.codexSessionsDir, cwd: worktree, provider: provider)

            let result = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)

            #expect(result.changed)
            let terminalID = try #require(result.terminalID)
            #expect(f.log.all == ["status", "stop flipped", "open"], "the runner stopped before the terminal opened")
            #expect(f.current.agentRuntime == .terminal)
            #expect(f.current.harnessConversationID == codexThread)
            #expect(f.managed.map(\.id) == [terminalID])
            #expect(f.appState.autoLaunchTerminals.contains(terminalID))
            #expect(f.managed.first?.name == AgentKind.codex.displayName)
            // What that terminal runs: `codex resume <the thread>`.
            let codex = OpenAICodexAgent(threadProviders: CodexThreadProviders(
                recorded: { _ in nil }, configured: { "openai" }, sessionsDir: { roots.codexSessionsDir }))
            let route = routed ? CodexGatewayArgs.Route(baseURL: "https://gw.example.test/v1", upstream: "chatgpt_codex") : nil
            let launch = try #require(codex.autoLaunchCommand(
                session: f.current, worktreePath: worktree, remoteControlEnabled: false,
                autoPermissionMode: false, telemetryPort: nil, gatewayRoute: route))
            #expect(launch.contains("resume '\(codexThread)'"), "\(launch)")
            #expect(!launch.contains("--last"))
        }
    }

    /// The provider check, both ways (crow#1874): a thread recorded under
    /// another `model_provider` than the session's Codex runs under now
    /// (its workspace's gateway routing for Codex changed) is refused before
    /// anything stops or closes.
    @Test func aCodexThreadUnderAnotherProviderIsRefusedBeforeAnythingStops() async throws {
        let sdk = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(sdk) }
        sdk.host.codexProvider = "crow-corveil"
        let expected = RuntimeSwitchError.codexProviderMismatch(
            name: "switchy", conversationID: codexThread, recorded: "openai", current: "crow-corveil")
        await #expect(throws: expected) {
            try await sdk.service.setRuntime(sessionID: sdk.session.id, to: .terminal)
        }
        #expect(sdk.runtime.recorded.isEmpty, "the runner still runs")
        #expect(sdk.current.agentRuntime == .sdk)
        #expect(sdk.managed.isEmpty)

        let terminal = fixture(runtime: .terminal, agent: .codex, conversation: codexThread)
        defer { cleanUp(terminal) }
        let (agent, _) = addTerminals(terminal, panePID: 300)
        terminal.world.add(300, exitsAt: nil)
        terminal.host.codexProvider = "crow-corveil"
        await #expect(throws: RuntimeSwitchError.self) {
            try await terminal.service.setRuntime(sessionID: terminal.session.id, to: .sdk)
        }
        #expect(terminal.host.destroyed.isEmpty, "the TUI keeps running")
        #expect(terminal.terminals.contains { $0.id == agent.id })
        #expect(terminal.runtime.recorded.isEmpty)
        #expect(terminal.current.agentRuntime == .terminal)

        let message = try #require(expected.errorDescription)
        #expect(message.contains("recorded under the model provider 'openai'"))
        #expect(message.contains("runs under 'crow-corveil' now"))
        #expect(message.contains("Nothing changed."))
    }

    /// A thread Codex wouldn't resume in this worktree is refused too: one
    /// recorded in another folder, a subagent's, or a rollout Crow can't read.
    @Test func aCodexThreadTheOtherRuntimeCantResumeIsRefused() async throws {
        let f = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(f) }
        let cases: [(CodexRolloutMeta?, String)] = [
            (CodexRolloutMeta(id: codexThread, cwd: "/elsewhere", modelProvider: "openai", isSubagent: false, createdAt: nil),
             "recorded for another cwd"),
            (CodexRolloutMeta(
                id: codexThread, cwd: f.appState.primaryWorktree(for: f.session.id)?.worktreePath,
                modelProvider: "openai", isSubagent: true, createdAt: nil),
             "subagent thread"),
            (nil, "its rollout has no session_meta line Crow can read"),
            // Another folder under another provider: routing the gateway back
            // wouldn't resume it, so the folder is what the refusal names.
            (CodexRolloutMeta(id: codexThread, cwd: "/elsewhere", modelProvider: "crow-corveil", isSubagent: false, createdAt: nil),
             "recorded for another cwd"),
        ]
        for (meta, why) in cases {
            f.host.codexThreads[codexThread] = meta
            await #expect(throws: RuntimeSwitchError.codexThreadUnresumable(
                name: "switchy", conversationID: codexThread, why: why)) {
                try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
            }
        }
        #expect(f.runtime.recorded.isEmpty)
        #expect(f.current.agentRuntime == .sdk)
        // With no rollout at all, it is the missing transcript.
        f.host.transcripts = []
        await #expect(throws: RuntimeSwitchError.noTranscript(name: "switchy", conversationID: codexThread)) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
    }

    /// Move a Codex fixture's thread to `archived_sessions`, as `codex
    /// archive` does: the transcript lookup no longer finds it.
    private func archiveCodexThread(_ f: Fixture, cwd: String? = nil, provider: String? = nil) {
        let worktree = f.appState.primaryWorktree(for: f.session.id)?.worktreePath
        f.host.transcripts.remove(codexThread)
        f.host.codexThreads[codexThread] = nil
        f.host.codexArchived[codexThread] = CodexRolloutMeta(
            id: codexThread, cwd: cwd ?? worktree, modelProvider: provider ?? f.host.codexProvider,
            isSubagent: false, createdAt: nil)
    }

    /// An archived Codex thread (crow#1874): its rollout is in
    /// `archived_sessions`, where the transcript lookup doesn't look. It moves
    /// to the SDK, whose runner unarchives it before it resumes it
    /// (`codex-bridge.mjs`, `resumeThread`), checked like any thread from
    /// that rollout. Read from real files, as the live ports read them.
    @Test func anArchivedCodexThreadMovesToTheSDK() async throws {
        let f = fixture(runtime: .terminal, agent: .codex, conversation: codexThread, mode: nil)
        defer { cleanUp(f) }
        let roots = transcriptRoots(f)
        let archivedDir = f.root.appendingPathComponent("harness-logs/codex-archived").path
        let worktree = try #require(f.appState.primaryWorktree(for: f.session.id)?.worktreePath)
        useRealTranscriptLookup(f, roots: roots)
        f.service.runtimeSwitch.ports.codexRollout = { id in
            CodexSessionThread.meta(conversationID: id, sessionsDir: roots.codexSessionsDir)
        }
        f.service.runtimeSwitch.ports.codexArchivedRollout = { id in
            CodexSessionThread.archivedMeta(conversationID: id, archivedDir: archivedDir)
        }
        try writeCodexRollout(codexThread, sessionsDir: archivedDir, cwd: worktree, provider: "openai", archived: true)
        let (agent, shell) = addTerminals(f, panePID: 200)
        f.host.paneCommands?[agent.id] = "codex"
        f.world.add(200, exitsAt: 0.2)

        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)

        #expect(result == RuntimeSwitchResult(
            sessionID: f.session.id, runtime: .sdk, conversationID: codexThread, changed: true))
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.current.harnessConversationID == codexThread)
        #expect(f.runtime.recorded == ["start"])
        #expect(f.terminals.map(\.id) == [shell.id])

        // An archived thread under another provider, or from another folder,
        // is refused as any thread is, before anything stops.
        for (cwd, provider, expected) in [
            (nil as String?, "crow-corveil", RuntimeSwitchError.codexProviderMismatch(
                name: "switchy", conversationID: codexThread, recorded: "crow-corveil", current: "openai")),
            ("/elsewhere", nil as String?, RuntimeSwitchError.codexThreadUnresumable(
                name: "switchy", conversationID: codexThread, why: "recorded for another cwd")),
        ] {
            let refused = fixture(runtime: .terminal, agent: .codex, conversation: codexThread, mode: nil)
            defer { cleanUp(refused) }
            archiveCodexThread(refused, cwd: cwd, provider: provider)
            let (tui, _) = addTerminals(refused, panePID: 300)
            refused.world.add(300, exitsAt: nil)
            await #expect(throws: expected) {
                try await refused.service.setRuntime(sessionID: refused.session.id, to: .sdk)
            }
            #expect(refused.host.destroyed.isEmpty, "the TUI keeps running")
            #expect(refused.terminals.contains { $0.id == tui.id })
            #expect(refused.runtime.recorded.isEmpty)
        }
    }

    /// A failed start of an archived thread's move to the SDK (crow#1874
    /// review): the runner failed before it unarchived the thread, so a
    /// terminal would start or adopt another one. The session goes back on
    /// the terminal runtime with no terminal, and the error says why and what
    /// to run. Once the runner did unarchive it, the rollback opens the
    /// terminal that resumes it, as for any thread. Read from real files, as
    /// the live ports read them.
    @Test func aFailedSwitchOfAnArchivedCodexThreadOpensNoTerminalThatWouldStartAnother() async throws {
        for unarchivedFirst in [false, true] {
            let f = fixture(runtime: .terminal, agent: .codex, conversation: codexThread, mode: nil)
            defer { cleanUp(f) }
            let roots = transcriptRoots(f)
            let archivedDir = f.root.appendingPathComponent("harness-logs/codex-archived").path
            let worktree = try #require(f.appState.primaryWorktree(for: f.session.id)?.worktreePath)
            useRealTranscriptLookup(f, roots: roots)
            f.service.runtimeSwitch.ports.codexRollout = { id in
                CodexSessionThread.meta(conversationID: id, sessionsDir: roots.codexSessionsDir)
            }
            f.service.runtimeSwitch.ports.codexArchivedRollout = { id in
                CodexSessionThread.archivedMeta(conversationID: id, archivedDir: archivedDir)
            }
            try writeCodexRollout(codexThread, sessionsDir: archivedDir, cwd: worktree, provider: "openai", archived: true)
            addTerminals(f)
            if unarchivedFirst {
                // `thread/unarchive` moved the rollout back, then the resume failed.
                let thread = codexThread
                f.runtime.onStart = {
                    await MainActor.run {
                        try? FileManager.default.removeItem(atPath: archivedDir)
                        try? self.writeCodexRollout(thread, sessionsDir: roots.codexSessionsDir, cwd: worktree, provider: "openai")
                    }
                }
            }
            f.runtime.failStart("Codex couldn't resume conversation \(codexThread): it is archived.")

            do {
                _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
                Issue.record("expected an error")
            } catch let error as RuntimeSwitchError {
                #expect(f.current.agentRuntime == .terminal)
                #expect(f.current.harnessConversationID == codexThread)
                if unarchivedFirst {
                    #expect(error == .startFailed("Codex couldn't resume conversation \(codexThread): it is archived."))
                    #expect(f.managed.count == 1, "the terminal resumes the unarchived thread")
                } else {
                    guard case .startFailedWithoutTerminal = error else { Issue.record("\(error)"); continue }
                    #expect(f.managed.isEmpty, "no terminal to start another thread in")
                    let message = error.localizedDescription
                    #expect(message.contains("The SDK runtime didn't start: Codex couldn't resume conversation"))
                    #expect(message.contains("without opening a terminal"))
                    #expect(message.contains("Run codex unarchive \(codexThread), then crow relaunch-agent --session \(f.session.id.uuidString)"))
                    #expect(!message.contains("resumes its conversation there"))
                }
            }
        }
    }

    /// The crash-loop fallback asks the same (crow#1874 review): an archived
    /// Codex thread moves to the terminal runtime without a terminal, and the
    /// supervisor's notice says why instead of "resumes the same
    /// conversation". A thread a terminal can take back gets its terminal.
    @Test func theFallbackOfAnArchivedCodexThreadOpensNoTerminalAndSaysWhy() async throws {
        let f = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(f) }
        archiveCodexThread(f)
        let note = try #require(f.service.fallBackToTerminalRuntime(sessionID: f.session.id))
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.harnessConversationID == codexThread)
        #expect(f.managed.isEmpty)
        #expect(note.hasPrefix("Crow moved this session to the terminal runtime without opening a terminal:"))
        #expect(note.contains("Run codex unarchive \(codexThread)"))
        #expect(!note.contains("model provider"))

        // Archived under another provider as well: the notice names both.
        let moved = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(moved) }
        archiveCodexThread(moved, provider: "crow-corveil")
        let both = try #require(moved.service.fallBackToTerminalRuntime(sessionID: moved.session.id))
        #expect(moved.managed.isEmpty)
        #expect(both.contains("recorded under the model provider 'crow-corveil'"))
        #expect(both.contains("Run codex unarchive \(codexThread) and route the workspace's gateway for Codex as it was"))

        let live = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(live) }
        #expect(live.service.fallBackToTerminalRuntime(sessionID: live.session.id) == nil)
        #expect(live.managed.count == 1)
    }

    /// The fallback asks the same of a Codex review and a Codex Manager, which
    /// run on the SDK since crow#1875 (crow#1874 review), each in its own
    /// folder. A review with an archived thread moves without a terminal, and
    /// the notice says what to run. A Manager still gets its terminal, since
    /// no verb would open one later, and the notice says that terminal
    /// doesn't continue the conversation instead of "resumes" it.
    @Test func theFallbackOfACodexReviewOrManagerSaysWhenATerminalCantResume() async throws {
        let review = fixture(runtime: .sdk, kind: .review, agent: .codex, conversation: codexThread, mode: "auto")
        defer { cleanUp(review) }
        archiveCodexThread(review)
        let reviewNote = try #require(review.service.fallBackToTerminalRuntime(sessionID: review.session.id))
        #expect(review.current.agentRuntime == .terminal)
        #expect(review.managed.isEmpty)
        #expect(reviewNote.hasPrefix("Crow moved this session to the terminal runtime without opening a terminal:"))
        #expect(reviewNote.contains("Run codex unarchive \(codexThread), then crow relaunch-agent --session \(review.session.id.uuidString)"))

        let manager = fixture(runtime: .sdk, kind: .manager, agent: .codex, conversation: codexThread)
        defer { cleanUp(manager) }
        manager.service.managerDevRoot = { manager.root.appendingPathComponent("devroot").path }
        let folder = try #require(manager.service.managerRuntimeCwd(manager.current))
        archiveCodexThread(manager, cwd: folder)
        let managerNote = try #require(manager.service.fallBackToTerminalRuntime(sessionID: manager.session.id))
        #expect(manager.current.agentRuntime == .terminal)
        #expect(manager.log.all.contains("open"), "a Manager keeps its terminal: \(manager.log.all)")
        #expect(managerNote.hasPrefix("Crow moved this Manager to the terminal runtime, but a terminal Codex can't resume"))
        #expect(managerNote.contains("conversation \(codexThread) (Codex has archived it)"))
        #expect(!managerNote.contains("relaunch-agent"))

        // Live threads in their own folders: each resumes in its terminal, as before.
        for kind in [SessionKind.review, .manager] {
            let live = fixture(runtime: .sdk, kind: kind, agent: .codex, conversation: codexThread, mode: "auto")
            defer { cleanUp(live) }
            live.service.managerDevRoot = { live.root.appendingPathComponent("devroot").path }
            if kind == .manager {
                live.host.codexThreads[codexThread] = CodexRolloutMeta(
                    id: codexThread, cwd: live.service.managerRuntimeCwd(live.current), modelProvider: "openai",
                    isSubagent: false, createdAt: nil)
            }
            #expect(live.service.fallBackToTerminalRuntime(sessionID: live.session.id) == nil, "\(kind)")
            #expect(live.log.all.contains("open"), "\(kind): \(live.log.all)")
        }
    }

    /// To the terminal, an archived thread is refused with what to run: the
    /// terminal restart (`CodexSessionThread.resumeID`) reads only `sessions`
    /// and would start another thread in its place.
    @Test func anArchivedCodexThreadIsRefusedForTheTerminalWithWhatToRun() async throws {
        let f = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(f) }
        archiveCodexThread(f)
        let expected = RuntimeSwitchError.codexThreadArchived(name: "switchy", conversationID: codexThread)
        await #expect(throws: expected) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        #expect(f.runtime.recorded.isEmpty, "the runner still runs")
        #expect(f.current.agentRuntime == .sdk)
        #expect(f.managed.isEmpty)
        let message = try #require(expected.errorDescription)
        #expect(message.contains("is archived"))
        #expect(message.contains("Nothing changed."))
        #expect(message.contains("Run codex unarchive \(codexThread), then switch again."))

        // Archived under another provider too (crow#1874 review): the refusal
        // names both, since unarchiving alone wouldn't resume it. One from
        // another folder is one no terminal resumes, archived or not.
        archiveCodexThread(f, provider: "crow-corveil")
        let moved = RuntimeSwitchError.codexThreadArchived(
            name: "switchy", conversationID: codexThread,
            providerChange: CodexProviderChange(recorded: "crow-corveil", current: "openai"))
        await #expect(throws: moved) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        let both = try #require(moved.errorDescription)
        #expect(both.contains("is archived"))
        #expect(both.contains("recorded under the model provider 'crow-corveil'"))
        #expect(both.contains("runs under 'openai' now"))
        #expect(both.contains("Run codex unarchive \(codexThread) and route the workspace's gateway for Codex as it was"))
        archiveCodexThread(f, cwd: "/elsewhere", provider: "crow-corveil")
        await #expect(throws: RuntimeSwitchError.codexThreadUnresumable(
            name: "switchy", conversationID: codexThread, why: "recorded for another cwd")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        #expect(f.runtime.recorded.isEmpty, "the runner still runs")
        #expect(f.current.agentRuntime == .sdk)

        // With no rollout in either folder, it is the missing transcript.
        f.host.codexArchived = [:]
        await #expect(throws: RuntimeSwitchError.noTranscript(name: "switchy", conversationID: codexThread)) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
    }

    /// Codex reviews and Managers switch as Codex work sessions do
    /// (crow#1874). To the terminal, a review's clone is made safe before its
    /// runner stops and again before its terminal opens; back, that terminal
    /// closes and its processes exit before the runner resumes the thread. A
    /// Codex job still doesn't switch: its runner sends one prompt per turn.
    @Test func aCodexReviewSwitchesBothWaysOnItsThread() async throws {
        let f = fixture(runtime: .sdk, kind: .review, agent: .codex, conversation: codexThread, mode: "auto")
        defer { cleanUp(f) }
        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        #expect(result.changed)
        #expect(result.conversationID == codexThread)
        let terminalID = try #require(result.terminalID)
        #expect(f.log.all == ["status", "review prep clone", "stop flipped", "review prep clone", "open"])
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID)
        #expect(f.current.harnessConversationID == codexThread)
        #expect(f.managed.map(\.id) == [terminalID])

        let back = fixture(runtime: .terminal, kind: .review, agent: .codex, conversation: codexThread, mode: "auto")
        defer { cleanUp(back) }
        let (agent, shell) = addTerminals(back, panePID: 210)
        back.host.paneCommands?[agent.id] = "codex"
        back.world.add(210, exitsAt: 0.2)
        back.runtime.onStart = { [world = back.world] in
            #expect(!world.anyAlive([210]), "the runner starts once the TUI is gone")
        }
        let sdk = try await back.service.setRuntime(sessionID: back.session.id, to: .sdk)
        #expect(sdk == RuntimeSwitchResult(
            sessionID: back.session.id, runtime: .sdk, conversationID: codexThread, changed: true))
        #expect(back.host.destroyed == [agent.id])
        #expect(back.terminals.map(\.id) == [shell.id])
        #expect(back.runtime.recorded == ["start"])
        #expect(back.current.agentRuntime == .sdk)
        #expect(back.current.harnessConversationID == codexThread)

        let job = fixture(runtime: .terminal, kind: .job, agent: .codex, conversation: codexThread)
        defer { cleanUp(job) }
        await #expect(throws: RuntimeSwitchError.notWorkSession(name: "switchy", kind: "job")) {
            try await job.service.setRuntime(sessionID: job.session.id, to: .sdk)
        }
    }

    /// A Codex Manager switches both ways in its own folder (crow#1874). Its
    /// runner starts once its agent pane has closed, in the folder
    /// `managerRunnerCwd` names, and its terminal opens there when it comes
    /// back. So a thread is checked against that folder, not one the pane had
    /// of its own: one recorded there is refused before anything closes.
    @Test func aCodexManagerSwitchesBothWaysInItsOwnFolder() async throws {
        let f = fixture(runtime: .terminal, kind: .manager, agent: .codex, conversation: codexThread)
        defer { cleanUp(f) }
        let (agent, shell) = addManagerTerminals(f, panePID: 340)
        f.world.add(340, exitsAt: 0.3)
        f.appState.hookState(for: f.session.id).activityState = .done
        let folder = try #require(f.service.managerRunnerCwd(f.current))
        #expect(folder != agent.cwd, "the pane had a folder of its own")
        #expect(f.service.managerRuntimeCwd(f.current) == agent.cwd)

        f.host.codexThreads[codexThread] = CodexRolloutMeta(
            id: codexThread, cwd: agent.cwd, modelProvider: "openai", isSubagent: false, createdAt: nil)
        await #expect(throws: RuntimeSwitchError.codexThreadUnresumable(
            name: "switchy", conversationID: codexThread, why: "recorded for another cwd")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.host.destroyed.isEmpty, "the TUI keeps running")
        #expect(f.runtime.recorded.isEmpty)

        f.host.codexThreads[codexThread] = CodexRolloutMeta(
            id: codexThread, cwd: folder, modelProvider: "openai", isSubagent: false, createdAt: nil)
        let result = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        #expect(result == RuntimeSwitchResult(
            sessionID: f.session.id, runtime: .sdk, conversationID: codexThread, changed: true))
        #expect(f.host.destroyed == [agent.id])
        #expect(f.terminals.map(\.id) == [shell.id], "its Shell tab stays")
        #expect(f.runtime.recorded == ["start"])
        #expect(f.current.agentRuntime == .sdk)

        // And back: the runner stops, then the Manager's own terminal opens
        // in that folder, on the same conversation.
        let back = try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        #expect(back.changed)
        let terminalID = try #require(back.terminalID)
        #expect(Array(f.log.all.suffix(2)) == ["stop flipped", "open"], "\(f.log.all)")
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.resumeByID)
        #expect(f.current.harnessConversationID == codexThread)
        let pane = try #require(f.terminals.first { $0.id == terminalID })
        #expect(pane.cwd == folder)
        #expect(f.terminals.contains { $0.id == shell.id })
    }

    /// A Codex Manager's refusals name the gateway that routes its Codex
    /// (crow#1874): an untagged Manager's is the Manager gateway, a tagged
    /// one's its workspace's (CROW-1478); a work session's or a review's, its
    /// workspace's.
    @Test func aCodexManagersProviderRefusalNamesItsGateway() async throws {
        let f = fixture(runtime: .sdk, kind: .manager, agent: .codex, conversation: codexThread)
        defer { cleanUp(f) }
        f.service.managerDevRoot = { f.root.appendingPathComponent("devroot").path }
        let folder = try #require(f.service.managerRunnerCwd(f.current))
        f.host.codexThreads[codexThread] = CodexRolloutMeta(
            id: codexThread, cwd: folder, modelProvider: "openai", isSubagent: false, createdAt: nil)
        f.host.codexProvider = "crow-corveil"
        let expected = RuntimeSwitchError.codexProviderMismatch(
            name: "switchy", conversationID: codexThread, recorded: "openai", current: "crow-corveil",
            gateway: "the Manager gateway (crow gateway set --manager)")
        await #expect(throws: expected) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .terminal)
        }
        #expect(f.runtime.recorded.isEmpty, "the runner still runs")
        let message = try #require(expected.errorDescription)
        #expect(message.contains("Route the Manager gateway (crow gateway set --manager) for Codex as it was"))

        var tagged = Session(name: "m", kind: .manager, agentKind: .codex)
        tagged.workspaceID = UUID()
        #expect(RuntimeSwitchController.codexGateway(of: tagged) == "its workspace's gateway")
        for kind in [SessionKind.work, .review] {
            #expect(RuntimeSwitchController.codexGateway(of: Session(name: "s", kind: kind, agentKind: .codex))
                == "the workspace's gateway")
        }
    }

    /// A Codex Manager whose move to the SDK fails while a terminal Codex
    /// can't take its thread back (archived, the runner failed before it
    /// unarchived it) still gets its terminal, since no verb would open one
    /// later, and the error says that terminal doesn't continue the
    /// conversation instead of naming `relaunch-agent`, which refuses
    /// Managers (crow#1874).
    @Test func aFailedSwitchOfACodexManagerStillOpensItsTerminalAndSaysItsANewConversation() async throws {
        let f = fixture(runtime: .terminal, kind: .manager, agent: .codex, conversation: codexThread)
        defer { cleanUp(f) }
        let (agent, _) = addManagerTerminals(f, panePID: 350)
        f.world.add(350, exitsAt: 0.3)
        f.appState.hookState(for: f.session.id).activityState = .done
        let folder = try #require(f.service.managerRunnerCwd(f.current))
        f.host.codexThreads[codexThread] = CodexRolloutMeta(
            id: codexThread, cwd: folder, modelProvider: "openai", isSubagent: false, createdAt: nil)
        // The rollout moves to archived_sessions while the runner fails.
        let thread = codexThread
        nonisolated(unsafe) let host = f.host
        f.runtime.onStart = {
            await MainActor.run {
                host.transcripts.remove(thread)
                host.codexArchived[thread] = host.codexThreads.removeValue(forKey: thread)
            }
        }
        f.runtime.failStart("Codex couldn't resume conversation \(codexThread): it is archived.")

        do {
            _ = try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
            Issue.record("expected an error")
        } catch let error as RuntimeSwitchError {
            guard case .startFailedOnANewConversation = error else { Issue.record("\(error)"); return }
            let message = error.localizedDescription
            #expect(message.hasPrefix("The SDK runtime didn't start: Codex couldn't resume conversation"))
            #expect(message.contains("Crow put the Manager back on the terminal runtime, but a terminal Codex can't "
                + "resume its conversation \(codexThread) (Codex has archived it)"))
            #expect(!message.contains("relaunch-agent"))
        }
        #expect(f.host.destroyed == [agent.id])
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.log.all.last == "open", "the Manager keeps a terminal: \(f.log.all)")
    }

    /// The flag-off move of a Codex review or Manager (crow#1874 review round
    /// 8): each goes through the switch, as a work session does, never
    /// stopped with only a log line. A live thread gets a terminal on it. One
    /// a terminal Codex can't resume (archived here) leaves a review on the
    /// terminal runtime without a terminal, with what to run; a Manager gets
    /// its terminal (`moveToTerminalStopped`), and the notice says it doesn't
    /// continue the conversation, naming no command.
    @Test func flagOffMovesACodexReviewOrManagerThroughTheSwitch() async throws {
        for archived in [false, true] {
            let review = fixture(runtime: .sdk, kind: .review, agent: .codex, conversation: codexThread, mode: "auto")
            defer { cleanUp(review) }
            if archived { archiveCodexThread(review) }
            review.host.flag = false
            await review.service.reconcileSDKRuntimeFlag()
            #expect(review.current.agentRuntime == .terminal)
            #expect(review.runtime.recorded.contains("stop flipped"))
            #expect(review.log.all.contains("review prep clone"), "made safe first: \(review.log.all)")
            if archived {
                #expect(review.managed.isEmpty, "no terminal to start another thread in")
                let notice = try #require(review.host.problems.first?.1)
                #expect(notice.hasPrefix("The SDK runtime is off, so Crow moved this session to the terminal runtime "
                    + "without opening a terminal:"))
                #expect(notice.contains("Run codex unarchive \(codexThread), then crow relaunch-agent --session "
                    + review.session.id.uuidString))
            } else {
                #expect(review.managed.count == 1, "a terminal on its thread")
                #expect(review.host.problems.isEmpty)
            }

            let f = fixture(runtime: .sdk, kind: .manager, agent: .codex, conversation: codexThread)
            defer { cleanUp(f) }
            f.service.managerDevRoot = { f.root.appendingPathComponent("devroot").path }
            let folder = try #require(f.service.managerRunnerCwd(f.current))
            f.host.codexThreads[codexThread] = CodexRolloutMeta(
                id: codexThread, cwd: folder, modelProvider: "openai", isSubagent: false, createdAt: nil)
            if archived { archiveCodexThread(f, cwd: folder) }
            f.host.flag = false
            await f.service.reconcileSDKRuntimeFlag()
            #expect(f.current.agentRuntime == .terminal)
            #expect(f.runtime.recorded.contains("stop flipped"))
            #expect(f.log.all.last == "open", "\(archived): \(f.log.all)")
            if archived {
                let notice = try #require(f.host.problems.first?.1)
                #expect(notice == "The SDK runtime is off, so Crow moved this Manager to the terminal runtime, but a "
                    + "terminal Codex can't resume its conversation \(codexThread) (Codex has archived it), so the "
                    + "agent in its terminal doesn't continue that conversation.")
            } else {
                #expect(f.host.problems.isEmpty)
            }
        }
    }

    /// A Codex Manager's notice follows its own launch (crow#1874 review round
    /// 9). That launch resumes by id whenever the rollout in `sessions`
    /// records the provider its Codex runs under now, whatever folder or
    /// source it records (`OpenAICodexAgent.resumableThreadID`, CROW-1409). So
    /// a thread `checkSwitch` refuses for its folder or source alone is
    /// resumed in the Manager's terminal, and the operator isn't told it
    /// wasn't. One refused for its folder whose terminal doesn't resume it is
    /// named for the launch's reason, its provider or Codex's archive.
    @Test func aCodexManagersNoticeSaysWhatItsTerminalDoes() async throws {
        /// A Codex SDK Manager whose thread was recorded in another folder,
        /// or in its own by a subagent.
        func manager(provider: String = "openai", subagent: Bool = false) throws -> Fixture {
            let f = fixture(runtime: .sdk, kind: .manager, agent: .codex, conversation: codexThread)
            f.service.managerDevRoot = { f.root.appendingPathComponent("devroot").path }
            let folder = try #require(f.service.managerRunnerCwd(f.current))
            f.host.codexThreads[codexThread] = CodexRolloutMeta(
                id: codexThread, cwd: subagent ? folder : "/elsewhere", modelProvider: provider,
                isSubagent: subagent, createdAt: nil)
            return f
        }

        // Another folder, or a subagent's, under the provider it runs under:
        // its terminal resumes it, so no path says otherwise.
        for subagent in [false, true] {
            let fallback = try manager(subagent: subagent)
            defer { cleanUp(fallback) }
            #expect(fallback.service.runtimeSwitch.codexTerminalRefusal(fallback.current) != nil,
                    "checkSwitch still refuses it")
            #expect(fallback.service.runtimeSwitch.codexManagerNotice(for: fallback.current) == nil)
            #expect(fallback.service.fallBackToTerminalRuntime(sessionID: fallback.session.id) == nil)
            #expect(fallback.log.all.last == "open", "\(fallback.log.all)")

            let flagOff = try manager(subagent: subagent)
            defer { cleanUp(flagOff) }
            flagOff.host.flag = false
            await flagOff.service.reconcileSDKRuntimeFlag()
            #expect(flagOff.current.agentRuntime == .terminal)
            #expect(flagOff.log.all.last == "open", "\(flagOff.log.all)")
            #expect(flagOff.host.problems.isEmpty, "\(flagOff.host.problems)")
        }

        // Another folder under another provider: the provider is why.
        let moved = try manager(provider: "crow-corveil")
        defer { cleanUp(moved) }
        let note = try #require(moved.service.fallBackToTerminalRuntime(sessionID: moved.session.id))
        #expect(note == "Crow moved this Manager to the terminal runtime, but a terminal Codex can't resume its "
            + "conversation \(codexThread) (it was recorded under the model provider 'crow-corveil', and its Codex "
            + "runs under 'openai' now), so the agent in its terminal doesn't continue that conversation.")
        #expect(moved.log.all.last == "open")

        // Another folder, archived: the archive is why, with the provider
        // change when there is one.
        for provider in ["openai", "crow-corveil"] {
            let archived = try manager()
            defer { cleanUp(archived) }
            archiveCodexThread(archived, cwd: "/elsewhere", provider: provider)
            #expect(archived.service.runtimeSwitch.codexTerminalRefusal(archived.current)
                == .codexThreadUnresumable(name: "switchy", conversationID: codexThread, why: "recorded for another cwd"))
            let notice = try #require(archived.service.runtimeSwitch.codexManagerNotice(for: archived.current))
            if provider == "openai" {
                #expect(notice.contains("conversation \(codexThread) (Codex has archived it)"), "\(notice)")
            } else {
                #expect(notice.contains("(Codex has archived it, and it was recorded under the model provider "
                    + "'crow-corveil' while its Codex runs under 'openai' now)"), "\(notice)")
            }
        }
    }

    /// The ticket's comment: turning the SDK runtime off moves a Codex SDK
    /// work session through the same switch, onto a terminal that resumes its
    /// thread, not stopped with no terminal.
    @Test func flagOffMovesACodexSDKSessionToATerminalOnItsThread() async throws {
        let f = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(f) }
        f.host.flag = false
        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.harnessConversationID == codexThread)
        #expect(f.current.resumeByID)
        #expect(f.managed.count == 1)
        #expect(f.log.all == ["status", "status", "stop flipped", "open"])
        #expect(f.host.problems.isEmpty)
        #expect(f.service.runtimeSwitch.waitingForIdle.isEmpty)

        // A busy one moves when its turn ends, as a Claude session does.
        let busy = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(busy) }
        busy.host.flag = false
        busy.runtime.set(turnState: "running")
        await busy.service.reconcileSDKRuntimeFlag()
        #expect(busy.current.agentRuntime == .sdk)
        busy.runtime.set(turnState: "idle")
        await busy.service.agentRunnerStatusChanged(sessionID: busy.session.id)
        #expect(busy.current.agentRuntime == .terminal)
        #expect(busy.managed.count == 1)

        // One whose thread the terminal can't resume still leaves the SDK,
        // stopped, with no terminal to start a different thread in, and the
        // operator hears how to get the conversation back.
        let moved = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(moved) }
        moved.host.flag = false
        moved.host.codexProvider = "crow-corveil"
        await moved.service.reconcileSDKRuntimeFlag()
        #expect(moved.current.agentRuntime == .terminal)
        #expect(moved.managed.isEmpty)
        #expect(moved.runtime.recorded.contains("stop flipped"))
        #expect(moved.host.problems.count == 1)
        let notice = try #require(moved.host.problems.first?.1)
        #expect(notice.contains("recorded under the model provider 'openai'"))
        #expect(notice.contains("crow relaunch-agent --session \(moved.session.id.uuidString)"))

        // So does one Codex archived, or one recorded in another folder, a
        // subagent's or unreadable: each with why and what to run.
        let unreadable: (Fixture) -> Void = { $0.host.codexThreads[self.codexThread] = nil }
        let elsewhere: (Fixture) -> Void = {
            $0.host.codexThreads[self.codexThread] = CodexRolloutMeta(
                id: self.codexThread, cwd: "/elsewhere", modelProvider: "openai", isSubagent: false, createdAt: nil)
        }
        let cases: [((Fixture) -> Void, [String])] = [
            ({ self.archiveCodexThread($0) }, ["Codex has archived its conversation", "Run codex unarchive \(codexThread), then crow relaunch-agent"]),
            ({ self.archiveCodexThread($0, provider: "crow-corveil") }, [
                "Codex has archived its conversation",
                "recorded under the model provider 'crow-corveil', and its Codex runs under 'openai' now",
                "Run codex unarchive \(codexThread) and route the workspace's gateway for Codex as it was, then run crow relaunch-agent",
            ]),
            (elsewhere, ["can't resume its conversation \(codexThread) (recorded for another cwd)", "to start its agent on a new conversation"]),
            (unreadable, ["(its rollout has no session_meta line Crow can read)"]),
        ]
        for (setUp, says) in cases {
            let other = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
            defer { cleanUp(other) }
            other.host.flag = false
            setUp(other)
            await other.service.reconcileSDKRuntimeFlag()
            #expect(other.current.agentRuntime == .terminal)
            #expect(other.managed.isEmpty, "no terminal to start another thread in")
            #expect(other.runtime.recorded.contains("stop flipped"))
            #expect(other.host.problems.count == 1)
            let body = try #require(other.host.problems.first?.1)
            for text in says { #expect(body.contains(text), "\(body)") }
            #expect(body.contains("crow relaunch-agent --session \(other.session.id.uuidString)"))
        }

        // A session with no rollout anywhere has nothing to bring back: it
        // moves stopped, as a Claude session with no transcript does.
        let gone = fixture(runtime: .sdk, agent: .codex, conversation: codexThread)
        defer { cleanUp(gone) }
        gone.host.flag = false
        gone.host.transcripts = []
        await gone.service.reconcileSDKRuntimeFlag()
        #expect(gone.current.agentRuntime == .terminal)
        #expect(gone.host.problems.isEmpty)
    }

    /// crow#2037: no terminal can resume an OpenCode SDK conversation, which
    /// is in Crow's own database. A crash loop leaves the session on the SDK,
    /// stopped, and says a message starts it again.
    @Test func anOpenCodeSessionsCrashLoopStaysOnTheSDK() async throws {
        let f = fixture(runtime: .sdk, agent: .openCode, conversation: "ses_1")
        defer { cleanUp(f) }
        let note = try #require(f.service.fallBackToTerminalRuntime(sessionID: f.session.id))
        #expect(f.current.agentRuntime == .sdk && f.current.harnessConversationID == "ses_1")
        #expect(f.managed.isEmpty)
        #expect(note.contains("stays on the SDK runtime, stopped") && note.contains("Send it a message"))

    }

    /// crow#2039: `set-runtime` refuses an OpenCode session of every kind that
    /// switches, both ways, before anything stops or closes, and the error is
    /// about OpenCode, not about an agent the SDK runtime doesn't run. `force`
    /// doesn't change that.
    @Test func anOpenCodeSessionDoesntSwitchEitherWay() async throws {
        for kind in [SessionKind.work, .review, .manager] {
            for (from, to) in [(AgentRuntime.sdk, AgentRuntime.terminal), (.terminal, .sdk)] {
                let f = fixture(runtime: from, kind: kind, agent: .openCode, conversation: "ses_1")
                defer { cleanUp(f) }
                f.host.transcripts.insert("ses_1")
                let error = await #expect(throws: RuntimeSwitchError.self) {
                    _ = try await f.service.setRuntime(sessionID: f.session.id, to: to, force: true)
                }
                #expect(error == .opencodeNotSwitchable(name: "switchy"), "\(kind) to \(to)")
                #expect(error?.localizedDescription.contains("Start a new session on the other runtime instead.") == true)
                #expect(f.current.agentRuntime == from && f.current.harnessConversationID == "ses_1")
                #expect(!f.log.all.contains { $0 == "open" || $0 == "start" || $0.hasPrefix("stop") }, "\(f.log.all)")
            }
        }
    }

    /// crow#2039: an OpenCode review's crash loop never opens a terminal, where
    /// OpenCode would load the pull request's own config, also when the runner
    /// failed before the review had a conversation. A job's doesn't either.
    @Test func anOpenCodeReviewOrJobNeverFallsBackToATerminal() throws {
        for kind in [SessionKind.review, .job] {
            for conversation in ["ses_1", nil] as [String?] {
                let f = fixture(runtime: .sdk, kind: kind, agent: .openCode, conversation: conversation)
                defer { cleanUp(f) }
                let note = try #require(f.service.fallBackToTerminalRuntime(sessionID: f.session.id))
                #expect(note.contains("stays on the SDK runtime, stopped"), "\(kind)")
                #expect(f.current.agentRuntime == .sdk && f.stored?.agentRuntime == .sdk, "\(kind)")
                #expect(f.managed.isEmpty && !f.log.all.contains("open"), "\(kind): \(f.log.all)")
            }
        }
    }

    /// crow#2039: an OpenCode Manager with a conversation stays on the SDK
    /// after a crash loop, since no terminal can resume it.
    @Test func anOpenCodeManagerWithAConversationStaysOnTheSDK() throws {
        let f = fixture(runtime: .sdk, kind: .manager, agent: .openCode, conversation: "ses_1")
        defer { cleanUp(f) }
        let note = try #require(f.service.fallBackToTerminalRuntime(sessionID: f.session.id))
        #expect(note.contains("stays on the SDK runtime, stopped"))
        #expect(f.current.agentRuntime == .sdk && f.current.harnessConversationID == "ses_1")
        #expect(!f.log.all.contains("open"))
    }

    /// crow#2039: with the SDK runtime off, an OpenCode Manager gets its
    /// terminal on a new conversation. Its id is set aside, in the store too,
    /// since `opencode --session` with it fails, and the notice names it.
    @Test func flagOffGivesAnOpenCodeManagerATerminalOnANewConversation() async throws {
        let f = fixture(runtime: .sdk, kind: .manager, agent: .openCode, conversation: "ses_1")
        defer { cleanUp(f) }
        f.service.managerDevRoot = { f.root.appendingPathComponent("devroot").path }
        f.host.flag = false
        await f.service.reconcileSDKRuntimeFlag()
        #expect(f.current.agentRuntime == .terminal && f.log.all.contains("open"), "\(f.log.all)")
        #expect(f.current.harnessConversationID == nil && f.stored?.harnessConversationID == nil)
        #expect(f.stored?.harnessConversationHistory == f.current.harnessConversationHistory)
        #expect(f.host.problems.count == 1)
        let notice = try #require(f.host.problems.first?.1)
        #expect(notice.contains("ses_1") && notice.contains("starts a new conversation"))
        #expect(!notice.contains("without opening a terminal"))
    }

    /// crow#2039: a handoff keeps the id for its brief; the new agent drops it.
    @Test func aHandoffOfAnOpenCodeManagerKeepsItsConversationForTheBrief() async throws {
        let f = fixture(runtime: .sdk, kind: .manager, agent: .openCode, conversation: "ses_1")
        defer { cleanUp(f) }
        try await f.service.runtimeSwitch.leaveSDKForHandoff(sessionID: f.session.id)
        #expect(f.current.agentRuntime == .terminal)
        #expect(f.current.harnessConversationID == "ses_1")
        #expect(!f.log.all.contains("open"))
    }

    /// crow#2039: what the notice tells a review and a job to do. Neither is
    /// sent to `relaunch-agent`: a review's terminal would load the pull
    /// request's config. A closed session hears nothing.
    @Test func flagOffTellsAnOpenCodeReviewAndJobToStartAgain() async throws {
        for (kind, says) in [(SessionKind.review, "Start the review again"), (.job, "Run the job again")] {
            let f = fixture(runtime: .sdk, kind: kind, agent: .openCode, conversation: "ses_1")
            defer { cleanUp(f) }
            f.host.flag = false
            await f.service.reconcileSDKRuntimeFlag()
            #expect(f.current.agentRuntime == .terminal && f.managed.isEmpty, "\(kind)")
            let notice = try #require(f.host.problems.first?.1, "\(kind)")
            #expect(notice.contains(says) && notice.contains("ses_1"), "\(notice)")
            #expect(!notice.contains("relaunch-agent"), "\(notice)")

            var closed = f.current
            closed.status = .completed
            #expect(RuntimeSwitchController.flagOffOpencodeNotice(closed, conversation: "ses_1") == nil)
        }
    }

    /// crow#2037 review: the primary Manager's agent can change to OpenCode
    /// while its old runner is busy. With no conversation it has nothing to
    /// lose, so it gets its terminal when its runner can't run, as one that
    /// changed to Cursor does, and hears that it starts a new conversation.
    @Test func anOpenCodeManagerWithNoConversationGoesToItsTerminal() async throws {
        for agent in [AgentKind.openCode, .cursor] {
            let f = fixture(runtime: .sdk, kind: .manager, agent: agent, conversation: nil)
            defer { cleanUp(f) }
            f.service.managerDevRoot = { f.root.appendingPathComponent("devroot").path }
            let note = f.service.fallBackToTerminalRuntime(sessionID: f.session.id)
            #expect(agent == .openCode ? note?.contains("starts a new conversation") == true : note == nil, "\(agent)")
            #expect(f.current.agentRuntime == .terminal, "\(agent)")
            #expect(f.log.all.contains("open"), "\(agent): \(f.log.all)")

            // The same with the SDK runtime off: a terminal, and no notice
            // that says there is none.
            let off = fixture(runtime: .sdk, kind: .manager, agent: agent, conversation: nil)
            defer { cleanUp(off) }
            off.service.managerDevRoot = { off.root.appendingPathComponent("devroot").path }
            off.host.flag = false
            await off.service.reconcileSDKRuntimeFlag()
            #expect(off.current.agentRuntime == .terminal && off.log.all.contains("open"), "\(agent): \(off.log.all)")
            #expect(off.host.problems.isEmpty, "\(agent): \(off.host.problems)")
        }
    }

    /// crow#2037: with the SDK runtime off nothing can run it there, so it
    /// moves to the terminal runtime with no terminal, and the operator hears
    /// that the conversation doesn't come along.
    @Test func flagOffMovesAnOpenCodeSessionStoppedAndSaysSo() async throws {
        for conversation in ["ses_1", nil] as [String?] {
            let f = fixture(runtime: .sdk, agent: .openCode, conversation: conversation)
            defer { cleanUp(f) }
            f.host.flag = false
            await f.service.reconcileSDKRuntimeFlag()
            #expect(f.current.agentRuntime == .terminal)
            #expect(f.managed.isEmpty)
            #expect(f.runtime.recorded.contains("stop flipped"))
            #expect(f.host.problems.count == 1)
            let notice = try #require(f.host.problems.first?.1)
            #expect(notice.contains("crow relaunch-agent --session \(f.session.id.uuidString)"))
            #expect(notice.contains("on a new conversation"))
        }
    }

    /// crow#2042, crow#2044: Crow can't carry a Grok Build or an Antigravity
    /// conversation to a terminal yet. A crash loop leaves the session on the SDK, stopped; `set-runtime`
    /// refuses it both ways; and with the SDK runtime off it moves stopped,
    /// and the operator hears that the conversation doesn't come along.
    @Test(arguments: [(AgentKind.grok, "a Grok Build"), (.antigravity, "an Antigravity")])
    func aGrokOrAntigravitySessionStaysOnItsRuntime(_ agent: AgentKind, named: String) async throws {
        let crashed = fixture(runtime: .sdk, agent: agent, conversation: "g-1")
        defer { cleanUp(crashed) }
        let note = try #require(crashed.service.fallBackToTerminalRuntime(sessionID: crashed.session.id))
        #expect(note.contains("stays on the SDK runtime, stopped") && note.contains("Send it a message"))
        #expect(note.contains("continue \(named) conversation"), "\(note)")
        #expect(crashed.current.agentRuntime == .sdk && crashed.current.harnessConversationID == "g-1")
        #expect(crashed.managed.isEmpty)

        for (from, to) in [(AgentRuntime.sdk, AgentRuntime.terminal), (.terminal, .sdk)] {
            let f = fixture(runtime: from, agent: agent, conversation: "g-1")
            defer { cleanUp(f) }
            f.host.transcripts.insert("g-1")
            let error = await #expect(throws: RuntimeSwitchError.self) {
                _ = try await f.service.setRuntime(sessionID: f.session.id, to: to, force: true)
            }
            #expect(error == .agentNotSwitchable(name: "switchy", agent: agent.rawValue))
            #expect(f.current.agentRuntime == from && f.current.harnessConversationID == "g-1")
        }

        for conversation in ["g-1", nil] as [String?] {
            let f = fixture(runtime: .sdk, agent: agent, conversation: conversation)
            defer { cleanUp(f) }
            f.host.flag = false
            await f.service.reconcileSDKRuntimeFlag()
            #expect(f.current.agentRuntime == .terminal && f.managed.isEmpty)
            #expect(f.host.problems.count == 1)
            let notice = try #require(f.host.problems.first?.1)
            #expect(notice.contains("crow relaunch-agent --session \(f.session.id.uuidString)"))
            #expect(notice.contains("on a new conversation"))
        }

        // The SDK runtime runs no Manager on either, so one gets its terminal.
        // Only the choice is checked: that terminal's launch writes to the real
        // `~/.grok` or `~/.gemini` (ADR 0012).
        #expect(RuntimeSwitchController.staysAfterCrashes(crashed.current).map(named.hasSuffix) == true)
        #expect(RuntimeSwitchController.staysAfterCrashes(Session(name: "Manager 2", kind: .manager, agentKind: agent)) == nil)
        #expect(RuntimeSwitchController.staysAfterCrashes(Session(name: "w", kind: .work, agentKind: .cursor)) == nil)
    }

    /// The pill follows `runtimeSwitchable` (crow#1873): Codex work sessions,
    /// reviews and Managers have it now (crow#1874), as Claude Code's do; no
    /// job does, and no other agent's session.
    @Test func runtimeSwitchableCoversCodexAsClaudeCode() {
        func row(_ kind: SessionKind, _ agent: AgentKind) -> Bool {
            Session(name: "s", kind: kind, agentKind: agent).runtimeSwitchable
        }
        for agent in [AgentKind.claudeCode, .codex] {
            #expect(row(.work, agent) && row(.review, agent) && row(.manager, agent), "\(agent)")
            #expect(!row(.job, agent), "\(agent)")
        }
        #expect(!row(.work, .cursor))
        #expect(!row(.manager, .cursor))
        for kind in [SessionKind.work, .review, .job, .manager] {
            #expect(!row(kind, .openCode), "its two runtimes keep separate databases (crow#2039)")
            #expect(!row(kind, .grok), "not yet (crow#2042)")
            #expect(!row(kind, .antigravity), "not yet (crow#2044)")
        }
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
        f.service.runtimeSwitch.ports.transcriptExists = { agent, id, cwd in
            HarnessTranscriptLocator.path(kind: agent, conversationID: id, cwd: cwd, roots: roots) != nil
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
        let f = fixture(runtime: .terminal, kind: .manager, agent: .cursor)
        defer { cleanUp(f) }
        await #expect(throws: RuntimeSwitchError.agentNotSwitchable(name: "switchy", agent: "cursor")) {
            try await f.service.setRuntime(sessionID: f.session.id, to: .sdk)
        }
        #expect(f.current.agentRuntime == .terminal)
        #expect(RuntimeSwitchError.agentNotSwitchable(name: "switchy", agent: "cursor").errorDescription
            == "Only Claude Code and Codex sessions switch runtimes in this release; switchy uses cursor.")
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
        await #expect(throws: RuntimeSwitchError.agentNotSwitchable(name: "switchy", agent: "cursor")) {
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
