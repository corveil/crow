#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import Crypto
import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// Runs each SDK session's agent in a detached runner process (crow#1618,
/// ADR 0035), and is the only thing in crowd that talks to one.
///
/// A runner is `node agent-runner.mjs` in its own session (setsid), so it
/// outlives crowd: a crowd restart or upgrade only closes the connection, and
/// the next crowd reconnects (`bootstrap`). While no crowd is connected the
/// turn goes on and the runner journals its events. crowd hands each event to
/// the sink, which commits them in batches, and acks an event only once the
/// sink reports it committed (crow#1620). On reconnect it asks for everything
/// after the last one the sink stored.
///
/// Calls for one session run in the order they were made. Engine code reaches
/// this through `AgentRuntimeControl`.
actor AgentRuntimeSupervisor: AgentRuntimeControl {
    /// The runner socket protocols this crowd speaks. The upper bound is
    /// `RUNNER_PROTOCOL_VERSION` in `agent-runtime/runner-core.mjs` (a test
    /// keeps them equal). A runner outside the range is asked to stop once
    /// idle, and a fresh one resumes the conversation.
    static let runnerProtocols: ClosedRange<Int> = 1...1

    struct Timing: Sendable {
        /// A runner found at startup that doesn't welcome crowd in this long is
        /// killed (SIGTERM, then SIGKILL after `killGrace`).
        var welcome: Duration = .seconds(5)
        /// A new runner has this long to start Node and listen.
        var startConnect: Duration = .seconds(15)
        var killGrace: Duration = .seconds(5)
        /// `stop` waits this long for the runner to exit on its own.
        var stopWait: Duration = .seconds(8)
        /// A `start` right after a `stop` waits this long for the old runner.
        var startWait: Duration = .seconds(8)
        /// A command the runner doesn't answer in this long fails as unavailable.
        var command: Duration = .seconds(30)
        /// The same for a Grok Build runner's `start` (crow#2042). Grok 2.x
        /// took over a minute to load a session on a busy Mac (crow#2040), so
        /// its runner gives it `GROK_LOAD_TIMEOUT_MS` (`grok-profile.mjs`),
        /// and this is longer, so the runner's own reason arrives.
        var grokStart: Duration = .seconds(130)
        /// The same for an Antigravity runner's `start` (crow#2044): it waits
        /// up to 7 s for an earlier `agy` of the session to end
        /// (`OWNER_EXIT_WAIT_MS`), reads the process table twice, then gives
        /// `agy` 25 s to load the conversation.
        var antigravityStart: Duration = .seconds(45)

        /// How long `harness`'s runner may take to answer `type`.
        func limit(_ type: String, harness: AgentRuntimeHarness) -> Duration {
            guard type == "start" else { return command }
            switch harness {
            case .grok: return max(grokStart, command)
            case .antigravity: return max(antigravityStart, command)
            default: return command
            }
        }
        var backoffMin: Duration = .milliseconds(100)
        var backoffMax: Duration = .seconds(5)
        var poll: Duration = .milliseconds(100)
        /// Three failures in ten minutes send the session back to the terminal.
        var crashWindow: TimeInterval = 600
        var crashLimit = 3
        var reaperInterval: Duration = .seconds(30)
        /// A completed session's runner is stopped once it has been idle this
        /// long, with no turn running and no approval or question open
        /// (crow#1685). Until then the operator's next message goes straight
        /// to it; after, that message starts a new one. An open session's
        /// runner is parked after as long (crow#1818).
        var completedIdle: TimeInterval = 600
        /// How long a runner whose SDK view is open in a browser may sit idle
        /// before it is parked anyway (crow#1818): someone looking at the
        /// session keeps it warm, but not for days.
        var viewedIdle: TimeInterval = 4 * 60 * 60
        /// How long an agent that typing started (``warm(session:)``) waits
        /// for its message after the last typing, whether or not the view is
        /// open, before it is parked again.
        var warmedIdle: TimeInterval = 5 * 60
    }

    /// What a runner is started with. `tools(harness)` only returns it when
    /// the host check (`AgentRuntimeStatusService`) passes for that harness.
    struct Tools: Sendable, Equatable {
        var nodePath: String
        /// The harness's executable: `claude`, `codex` (crow#1872),
        /// `opencode` (crow#2037), `grok` (crow#2042) or `agy` (crow#2044).
        var binaryPath: String
        var bundle: AgentRuntimeBundle
        var nodeVersion: String?
        /// What `binaryPath` reported for `--version`.
        var binaryVersion: String?
        var harness: AgentRuntimeHarness = .claude
    }

    /// What the supervisor reads from, and does to, Crow's sessions.
    struct Sessions: Sendable {
        var session: @Sendable (UUID) async -> Session?
        var all: @Sendable () async -> [Session]
        /// `AppConfig.sdkRuntime.enabled`.
        var flagEnabled: @Sendable () async -> Bool
        var coderViewAutoPermissionMode: @Sendable () async -> Bool
        /// `AppState.reviewAutoPermissionMode`: a review's first mode (#1635).
        var reviewAutoPermissionMode: @Sendable () async -> Bool = { true }
        /// `AppConfig.managerAutoPermissionMode` (ADR 0004): a Manager's first
        /// start runs in `auto` while it is on, else `default` (crow#1634).
        var managerAutoPermissionMode: @Sendable () async -> Bool = { true }
        /// `AppConfig.sdkRuntime.promptSuggestions` (#1734), read afresh per
        /// start: whether the runner asks Claude Code for a suggested next
        /// message after each turn.
        var promptSuggestions: @Sendable () async -> Bool = { true }
        /// Whether the operator chose for the session's agent and kind to run
        /// without asking (`SDKRuntimeSettings.runsWithoutAsking(agent:kind:)`,
        /// crow#2039), read afresh from the config each time: OpenCode's jobs
        /// and Managers only.
        var runsWithoutAsking: @Sendable (Session) async -> Bool = { _ in false }
        /// Whether an agent (not a shell) runs in the session's managed tmux panes.
        var terminalAgent: @Sendable (UUID) async -> TerminalAgent
        /// Hooks, gateway env and the launch gate in the worktree, as for a
        /// terminal launch. Returns the worktree, nil when there is none. A
        /// Manager has no worktree: its folder is the one its terminal would
        /// run in (crow#1634).
        var prepareLaunch: @Sendable (UUID) async -> String?
        /// Folders the agent may use besides its own: an extra Manager's
        /// development root, as its terminal's `--add-dir` (crow#1634). Never
        /// a blanket list (ADR 0004).
        var additionalDirectories: @Sendable (UUID) async -> [String] = { _ in [] }
        /// The runner's environment (`AgentRuntimeEnvironment`).
        var environment: @Sendable (UUID) async -> [String: String]
        /// Why the session can't start with this environment, nil when it can:
        /// an OpenCode, Grok Build or Antigravity session whose workspace has a gateway Crow can't send
        /// it through (crow#2037), or an Antigravity one whose workspace has any (crow#2044). Asked before anything is started.
        var startRefusal: @Sendable (UUID, _ environment: [String: String]) async -> String? = { _, _ in nil }
        /// Options the session's kind adds to `start`: a review's settings
        /// sources and flag settings (`ReviewSDKLaunch`, #1635). Passed to
        /// the runner as they are.
        var startOptions: @Sendable (UUID) async -> [String: JSONValue] = { _ in [:] }
        /// Persist the SDK conversation id a runner of `harness` reports, as
        /// a SessionStart hook does. Nothing when the session runs another
        /// agent now: a runner can outlive the primary Manager's agent change,
        /// and the next start would resume its id with the wrong harness
        /// (crow#1875). Checked where it is written, so the change can't land
        /// between a check and the write.
        var recordConversationID: @Sendable (UUID, String, AgentRuntimeHarness) async -> Void
        var setPermissionMode: @Sendable (UUID, String) async -> Void
        /// Persist the model and effort the session runs with (crow#1631).
        /// Nil leaves a field as it is.
        var setModelAndEffort: @Sendable (UUID, _ model: String?, _ effort: String?) async -> Void = { _, _, _ in }
        /// A turn ended (`turn.completed`), with its status, after the
        /// runner's state was published: the message queue sends its head or
        /// holds (crow#1631).
        var turnCompleted: @Sendable (UUID, _ status: String) async -> Void = { _, _ in }
        /// Put the session back on the terminal runtime. Called once its
        /// runner has stopped: crowd opens a terminal that resumes the same
        /// conversation (crow#1624). Returns what happened instead, for the
        /// notice, nil when it moved so: a review whose clone can't be made
        /// safe for a terminal agent stays on the SDK runtime (crow#1635), and
        /// a Codex thread a terminal Codex can't take back moves with no
        /// terminal, or for a Manager onto a terminal that doesn't continue
        /// it (crow#1874).
        var fallBackToTerminal: @Sendable (UUID) async -> String?
        /// Push an `agentRuntimeFallback` notification.
        var notifyFallback: @Sendable (_ session: UUID, _ body: String) async -> Void
        /// A runner's visible state changed (its turn, open requests or
        /// lifecycle). The flag-off reconciler waits on it (crow#1624).
        var statusChanged: @Sendable (UUID) async -> Void = { _ in }
        /// Whether auto-respond has a prompt in flight for the session, or
        /// holds one for a reason other than its runner
        /// (`AutoRespondCoordinator.keepsRunnerUp`): a park would only delay it.
        var autoRespondKeepsRunner: @Sendable (UUID) async -> Bool = { _ in false }
        /// How many browsers follow the session's SDK view
        /// (`AgentEventHub.subscriberCount`).
        var viewers: @Sendable (UUID) async -> Int = { _ in 0 }
        /// Record when the session's runner was parked, or clear it (nil):
        /// `Session.agentParkedAt`, persisted (crow#1818).
        var setParked: @Sendable (UUID, Date?) async -> Void = { _, _ in }
        /// Record when the crash limit stopped a session that stays on the
        /// SDK runtime, or clear it (nil): `Session.agentCrashStoppedAt`,
        /// persisted (crow#2037).
        var setCrashStopped: @Sendable (UUID, Date?) async -> Void = { _, _ in }
        /// The session's stored calls to the scheduling tools
        /// (``AgentArmedSchedules/toolNames``), oldest first: what a runner's
        /// Claude Code armed before this crowd saw it (crow#1818).
        var scheduleCalls: @Sendable (UUID) async -> [AgentArmedSchedules.Call] = { _ in [] }
    }

    private final class Pending {
        let frame: [String: JSONValue]
        var waiters: [CheckedContinuation<[String: JSONValue], Error>] = []
        init(frame: [String: JSONValue]) { self.frame = frame }
    }

    /// One runner crowd knows about.
    private final class Slot {
        let token = UUID()
        let session: UUID
        var record: AgentRunnerRecord
        var state: AgentRunnerState
        /// crowd's child, so its exit arrives through `childExited`.
        let spawned: Bool
        var connection: (any AgentRunnerConnection)?
        var epoch = 0
        var welcome: RunnerWelcome?
        var welcomeEpoch = -1
        var welcomeWaiters: [(epoch: Int, continuation: CheckedContinuation<RunnerWelcome?, Never>)] = []
        /// The highest `runner_seq` whose hand-over to the sink started, and
        /// whose hand-over returned. The sink keeps what it was handed until
        /// it is committed, so a resend at or below `stored` is skipped.
        var reserved = 0
        var stored = 0
        /// The highest `runner_seq` the sink reported committed: what crowd
        /// acks.
        var committed = 0
        /// The connection the last ack went out on, and what it covered.
        var ackEpoch = -1
        var ackSent = 0
        /// Woken whenever a hand-over finishes.
        var storeWaiters: [CheckedContinuation<Void, Never>] = []
        /// A connection on which a commit failed: the rest of its events are
        /// dropped unacked, and the runner resends them after a reconnect.
        var failedEpoch = -1
        /// Commits failed in a row; reconnects back off by it, so a sink that
        /// keeps failing isn't retried ten times a second.
        var storeFailures = 0
        /// Which `reconnect` owns `reconnecting`, so a finished one never
        /// clears a newer one's.
        var reconnectGeneration = 0
        var pending: [String: Pending] = [:]
        var reconnecting: Task<Void, Never>?
        /// A start or reattach is connecting: a dropped attempt is its to retry.
        var connecting = false
        var exited = false
        var exitHandled = false
        var expectedExit = false
        var replaceAfterExit = false
        /// It runs another agent than the session's now (crow#1875): a
        /// refused replacement moves the session to the terminal runtime, as
        /// a refused Manager launch does, instead of leaving it with neither.
        var replacesAnotherAgent = false
        var sawEnded = false
        var conversationID: String?
        var turnState: String?
        var openRequests: Set<String> = []
        /// The tasks the runner runs that aren't ambient (crow#1696): from its
        /// welcome, then its `task.updated` events. Background work outlives
        /// its turn, and stopping the runner ends it.
        var liveTasks: Set<String> = []
        /// The wakeups and crons its Claude Code armed in its own process
        /// (crow#1818): from the store when the slot is made, then its
        /// `item.upserted` events. A park would drop them.
        var schedules = AgentArmedSchedules()
        /// The usage limit the runner reported (crow#1623); see
        /// ``AgentRunnerInfo/usageLimit``.
        var usageLimit: AgentUsageLimit?
        /// When the runner last reported ``usageLimit`` (each report renews it).
        var usageLimitReportedAt: Date?
        /// A Stop in progress (crow#1631), cleared when its turn ends.
        var stop: AgentStopState?
        /// The context window's use and the model, from the runner's events.
        var context: AgentContextUsage?
        var model: String?
        /// The models Claude Code offers, once read from this runner.
        var catalog: AgentRuntimeCatalog?
        /// Model and effort changes so far: a catalog read across one is old.
        var optionChanges = 0
        /// When this runner last did anything: it was started or adopted, it
        /// sent an event, or crowd sent it a message or an answer. A
        /// completed session's runner idle since long enough is retired
        /// (crow#1685), and an open one's parked (crow#1818).
        var lastActivity: Date
        /// Set while the runner is up only because the operator began to type
        /// (``warm(session:)``) and nothing has reached its agent yet: when
        /// they last typed. The session stays recorded as parked meanwhile.
        var warmedAt: Date?

        init(session: UUID, record: AgentRunnerRecord, state: AgentRunnerState, spawned: Bool, at: Date) {
            self.session = session
            self.record = record
            self.state = state
            self.spawned = spawned
            lastActivity = at
        }

        var greeted: Bool { connection != nil && welcomeEpoch == epoch }
    }

    struct RunnerWelcome: Sendable, Equatable {
        var runnerID: String
        var protocolVersion: Int
        var versions: [String: String]
        var pid: Int32
        var sdkSessionID: String?
        var turnState: String?
        var pendingRequests: [String]
        /// Absent from a runner older than crow#1696: none known.
        var liveTasks: [String]
        /// The harnesses this runner build can start (crow#1868). Nil from a
        /// runner older than that, which starts Claude only.
        var harnesses: [String]?
        /// It sends nothing to a model OpenCode hosts that nobody chose.
        /// False from a runner older than that, which only warned.
        var refusesHostedModel: Bool
        var lastSeq: Int
        var started: Bool
        var closing: Bool

        init?(_ frame: [String: JSONValue]) {
            guard frame["type"]?.stringValue == "welcome", let id = frame["runner_id"]?.stringValue,
                  let proto = frame["protocol"]?.intValue, let pid = frame["pid"]?.intValue else { return nil }
            runnerID = id
            protocolVersion = proto
            self.pid = Int32(truncatingIfNeeded: pid)
            var versions: [String: String] = [:]
            for (key, value) in frame["versions"]?.objectValue ?? [:] {
                switch value {
                case .string(let s): versions[key] = s
                case .int(let i): versions[key] = String(i)
                case .double(let d): versions[key] = String(d)
                default: break
                }
            }
            self.versions = versions
            sdkSessionID = frame["sdk_session_id"]?.stringValue
            turnState = frame["turn_state"]?.stringValue
            pendingRequests = (frame["pending_requests"]?.arrayValue ?? []).compactMap(\.stringValue)
            liveTasks = (frame["live_tasks"]?.arrayValue ?? []).compactMap(\.stringValue)
            harnesses = frame["harnesses"]?.arrayValue?.compactMap(\.stringValue)
            refusesHostedModel = frame["refuses_hosted_model"]?.boolValue ?? false
            lastSeq = frame["last_seq"]?.intValue ?? 0
            started = frame["started"]?.boolValue ?? false
            closing = frame["closing"]?.boolValue ?? false
        }
    }

    /// The latest state of every runner, readable without waiting on the actor.
    final class Board: @unchecked Sendable {
        private let lock = NSLock()
        private var infos: [UUID: AgentRunnerInfo] = [:]
        private var observer: (@Sendable (UUID) -> Void)?
        /// The model catalogs read from runners (crow#1631), per session, and
        /// the latest of any session's per agent, which the pickers show until
        /// a session's own is read: a Codex session never shows Claude Code's
        /// models, nor the reverse (crow#1872).
        private var catalogs: [UUID: AgentRuntimeCatalog] = [:]
        private var latestCatalogs: [AgentKind: AgentRuntimeCatalog] = [:]

        func catalog(_ id: UUID) -> AgentRuntimeCatalog? {
            lock.lock()
            defer { lock.unlock() }
            return catalogs[id]
        }

        func latest(agent: AgentKind) -> AgentRuntimeCatalog? {
            lock.lock()
            defer { lock.unlock() }
            return latestCatalogs[agent]
        }

        func setCatalog(_ id: UUID, _ catalog: AgentRuntimeCatalog, agent: AgentKind) {
            lock.lock()
            catalogs[id] = catalog
            latestCatalogs[agent] = catalog
            lock.unlock()
        }

        /// Change the session's own list in place (its model and effort).
        func updateCatalog(_ id: UUID, _ body: (inout AgentRuntimeCatalog) -> Void) {
            lock.lock()
            if var catalog = catalogs[id] {
                body(&catalog)
                catalogs[id] = catalog
            }
            lock.unlock()
        }

        func get(_ id: UUID) -> AgentRunnerInfo? {
            lock.lock()
            defer { lock.unlock() }
            return infos[id]
        }

        func set(_ id: UUID, _ info: AgentRunnerInfo?) {
            lock.lock()
            let changed = infos[id]?.state != info?.state
            infos[id] = info
            let observer = changed ? self.observer : nil
            lock.unlock()
            observer?(id)
        }

        /// Called, outside the lock, with the session whose runner changed
        /// state: what the SDK session status (#1621) re-derives on.
        func observe(_ observer: @escaping @Sendable (UUID) -> Void) {
            lock.lock()
            self.observer = observer
            lock.unlock()
        }
    }

    nonisolated let board = Board()
    let directory: AgentRunnerDirectory
    private let host: any AgentRunnerHost
    private let sink: any AgentRuntimeEventSink
    private let sessions: Sessions
    /// The host tools for the harness a session runs (crow#1872).
    private let tools: @Sendable (AgentRuntimeHarness) async -> Result<Tools, AgentRuntimeError>
    private let timing: Timing
    private let crowdVersion: String
    /// Where a Codex session's plan windows go (crow#1875): the host's
    /// runtime status reads them. Nil records nothing.
    private let codexUsage: CodexUsageLedger?
    private let log: @Sendable (String) -> Void
    private let now: @Sendable () -> Date

    private var slots: [UUID: Slot] = [:]
    private var tails: [UUID: Task<Void, Never>] = [:]
    private var failures: [UUID: [Date]] = [:]
    /// Sessions whose agent typing started for nothing: no message came, or
    /// it didn't start. Typing starts it again only after the next message, so
    /// a SessionStart hook runs at most once more than without this.
    private var warmedForNothing: Set<UUID> = []
    private var reaper: Task<Void, Never>?
    private var detached = false
    /// Told when a runner exits without being asked to, after the crash-loop
    /// accounting: restart recovery (crow#1625).
    private var unexpectedExitHandler: (@Sendable (UUID) async -> Void)?

    init(
        directory: AgentRunnerDirectory,
        host: any AgentRunnerHost,
        sink: any AgentRuntimeEventSink,
        sessions: Sessions,
        tools: @escaping @Sendable (AgentRuntimeHarness) async -> Result<Tools, AgentRuntimeError>,
        timing: Timing = Timing(),
        crowdVersion: String,
        codexUsage: CodexUsageLedger? = nil,
        log: @escaping @Sendable (String) -> Void,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.codexUsage = codexUsage
        self.directory = directory
        self.host = host
        self.sink = sink
        self.sessions = sessions
        self.tools = tools
        self.timing = timing
        self.crowdVersion = crowdVersion
        self.log = log
        self.now = now
        sink.setCommitHandler { [weak self] commit in await self?.committed(commit) }
    }

    // MARK: - AgentRuntimeControl

    func start(session: UUID) async throws -> AgentRunnerInfo {
        try await inOrder(session) {
            let info = try await self.startNow(session)
            await self.warmedIsUsed(session)
            return info
        }
    }

    @discardableResult
    func warm(session id: UUID) async -> Bool {
        // They type on: the agent this started waits on.
        if let slot = slots[id], slot.warmedAt != nil, [.starting, .running, .reconnecting].contains(slot.state) {
            slot.warmedAt = now()
            return true
        }
        guard !warmedForNothing.contains(id) else { return false }
        return (try? await inOrder(id) { await self.warmNow(id) }) ?? false
    }

    /// Start a parked session's runner, then `claude` in it, which otherwise
    /// starts with the first message. Everything is checked here, in the
    /// session's order: a message that came first has started its own, and a
    /// runner that runs for any other reason is left as it is.
    private func warmNow(_ id: UUID) async -> Bool {
        if let slot = slots[id], ![.stopping, .stopped].contains(slot.state) {
            guard slot.warmedAt != nil else { return false }
            slot.warmedAt = now()
            return true
        }
        guard !warmedForNothing.contains(id), let session = await sessions.session(id),
              session.agentStartsWhileTyping else { return false }
        log("agent runner for \(id.uuidString): the operator is typing; starting it for their message")
        do {
            _ = try await startNow(id, warming: true)
        } catch {
            // The message starts it again, and says what is wrong.
            log("agent runner for \(id.uuidString): not started while the operator types: \(error.localizedDescription)")
            warmedForNothing.insert(id)
            return false
        }
        guard let slot = slots[id], slot.state == .running, slot.warmedAt != nil else { return false }
        // Not awaited, so no message waits behind it. A runner from before
        // `warm` refuses it: its `claude` starts with the message, as before.
        try? slot.connection?.send([
            "type": .string("warm"), "command_id": .string("warm-\(UUID().uuidString.lowercased())"),
        ])
        return true
    }

    /// Something reaches the agent that typing started: from here on its
    /// runner is like any other, and the park is over.
    private func warmedIsUsed(_ id: UUID) async {
        warmedForNothing.remove(id)
        guard let slot = slots[id], slot.warmedAt != nil else { return }
        slot.warmedAt = nil
        slot.lastActivity = now()
        publish(slot)
        if await sessions.session(id)?.agentParkedAt != nil { await sessions.setParked(id, nil) }
    }

    func send(
        session: UUID, content: [AgentRuntimeContentBlock], attachments: [AgentRuntimeAttachment], commandID: UUID,
        mode: AgentRuntimeSendMode
    ) async throws {
        guard !content.isEmpty || !attachments.isEmpty else { throw AgentRuntimeError.refused("A message needs content.") }
        var fields: [String: JSONValue] = ["mode": .string(mode.rawValue)]
        if !attachments.isEmpty {
            fields["attachments"] = .array(attachments.map(\.json))
            // One text block goes as a string, so the runner adds the file
            // list to that text rather than as a block of its own.
            if content.count == 1, case .text(let text) = content[0] {
                fields["content"] = .string(text)
            } else {
                fields["content"] = .array(content.map(\.json))
            }
        } else {
            fields["content"] = .array(content.map(\.json))
        }
        let frame = fields
        // Noted before it waits its turn: a retirement queued behind it then
        // sees a runner that isn't idle (crow#1685).
        noteActivity(session)
        _ = try await inOrder(session) {
            await self.warmedIsUsed(session)
            return try await self.command(session, "message", frame, commandID: commandID.uuidString.lowercased())
        }
    }

    func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws {
        // The runner takes these four; anything else would come back refused.
        guard AgentRequestDecision.runtimeDecisions.contains(response.decision) else {
            throw AgentRuntimeError.refused(AgentInputError.unsupportedDecision(response.decision.rawValue).localizedDescription)
        }
        var fields: [String: JSONValue] = [
            "request_id": .string(requestID), "decision": .string(response.decision.rawValue),
        ]
        if let feedback = response.feedback { fields["feedback"] = .string(feedback) }
        if let answers = response.answers {
            fields["answers"] = .object(answers.mapValues { .array($0.map { .string($0) }) })
        }
        let frame = fields
        noteActivity(session)
        _ = try await inOrder(session) { try await self.command(session, "respond", frame, commandID: commandID) }
    }

    func interrupt(session: UUID, commandID: String) async throws {
        _ = try await inOrder(session) {
            let answer = try await self.command(session, "interrupt", [:], commandID: commandID)
            // The runner answers `idle` when no turn ran: nothing to stop.
            if answer["idle"]?.boolValue != true { await self.noteStop(session, force: false) }
            return answer
        }
    }

    func forceStop(session: UUID, commandID: String) async throws {
        _ = try await inOrder(session) {
            let answer = try await self.command(session, "force_stop", [:], commandID: commandID)
            await self.noteStop(session, force: true)
            return answer
        }
    }

    /// What a runner from before crow#1697 answers `stop_task` with.
    static let unknownStopTask = "unknown command stop_task"

    func stopTask(session: UUID, taskID: String?, commandID: String) async throws -> [AgentTaskStopOutcome] {
        // It waits its turn behind a start, but not for its answer: the
        // runner waits up to 5 s for the task to end, and a message sent
        // meanwhile shouldn't wait behind that.
        try await inOrder(session) {}
        let fields: [String: JSONValue] = taskID.map { ["task_id": .string($0)] } ?? ["all": .bool(true)]
        let answer: [String: JSONValue]
        do {
            answer = try await command(session, "stop_task", fields, commandID: commandID)
        } catch AgentRuntimeError.runnerFailed(let why) where why.hasPrefix(Self.unknownStopTask) {
            throw AgentRuntimeError.refused(
                "This session's SDK runner is older than this Crow and can't stop a single task. "
                    + "crow interrupt --force ends all of its work; a runner this Crow starts can stop one task.")
        }
        guard taskID != nil else {
            return (answer["tasks"]?.arrayValue ?? []).compactMap(AgentTaskStopOutcome.init(json:))
        }
        return AgentTaskStopOutcome(json: .object(answer)).map { [$0] } ?? []
    }

    @discardableResult
    func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
        -> AgentOptionsReceipt
    {
        // Checked against the session's harness (crow#1872).
        let row = await sessions.session(session)
        let agent = row?.agentKind ?? .claudeCode
        var withoutAsking = false
        if let row { withoutAsking = await sessions.runsWithoutAsking(row) }
        let modes = AgentRuntimePermissionMode.modes(for: agent, withoutAsking: withoutAsking)
        if let mode = options.permissionMode, !modes.contains(mode) {
            throw AgentRuntimeError.refused(
                "Unknown permission mode \(mode). "
                    + AgentRuntimePermissionMode.unknownMode(modes, asked: mode, agent: agent))
        }
        // Empty is back to the model's default effort.
        if let effort = options.effort, !effort.isEmpty,
           let why = AgentComposerOptions.effortProblem(effort, agent: agent) {
            throw AgentRuntimeError.refused(why)
        }
        return try await inOrder(session) { try await self.setOptionsNow(session, options, commandID: commandID) }
    }

    func catalog(session: UUID) async throws -> AgentRuntimeCatalog {
        try await inOrder(session) { try await self.catalogNow(session) }
    }

    /// Not in the session's order: this read may take Claude Code's start, and
    /// a message sent meanwhile mustn't wait for it.
    func refreshedCatalog(session: UUID) async throws -> AgentRuntimeCatalog {
        try await readCatalog(session)
    }

    nonisolated func latestCatalog(agent: AgentKind) -> AgentRuntimeCatalog? { board.latest(agent: agent) }

    nonisolated func cachedCatalog(session: UUID) -> AgentRuntimeCatalog? {
        board.catalog(session)
    }

    /// Opens the event store before a runner's events have to go there
    /// (crow#1677). Every start checks it; a runtime switch checks it before
    /// it changes anything.
    func openEventStore() async throws {
        do {
            try await sink.prepare()
        } catch {
            throw AgentRuntimeError.refused(error.localizedDescription)
        }
    }

    func stop(session: UUID, reason: String) async throws {
        try await inOrder(session) { await self.stopNow(session, reason: reason) }
    }

    func status(session: UUID) async -> AgentRunnerInfo {
        slots[session].map(info) ?? .stopped
    }

    nonisolated func runnerInfo(session: UUID) -> AgentRunnerInfo {
        board.get(session) ?? .stopped
    }

    // MARK: - Startup and shutdown

    /// Call `handler` with the session whenever its runner exits without
    /// being asked to while crowd runs, once that exit has counted toward the
    /// crash-loop fallback. crowd hands it to restart recovery (crow#1625).
    func onUnexpectedExit(_ handler: @escaping @Sendable (UUID) async -> Void) {
        unexpectedExitHandler = handler
    }

    /// Reattach to the runners a previous crowd left (`rt/*.json`): connect,
    /// check each is the process its record names, and resume from the last
    /// event the sink stored. Then clear files no runner owns and start the
    /// reaper. Run once, off the startup path.
    func bootstrap() async {
        do {
            try directory.ensure()
        } catch {
            log("WARNING: agent runners off: \(error.localizedDescription)")
            return
        }
        let all = await sessions.all()
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let found = directory.recordFiles()
        await withTaskGroup(of: Void.self) { group in
            for (id, record) in found {
                let session = byID[id]
                group.addTask {
                    try? await self.inOrder(id) { await self.reattach(id, record: record, session: session) }
                }
            }
        }
        // Files no record owns. Checked at the moment of each removal: a
        // `start` may have created a record since the scan.
        func orphaned(_ id: UUID) -> Bool {
            slots[id] == nil && !FileManager.default.fileExists(atPath: directory.recordPath(id))
        }
        for id in directory.sessionsWith(ext: "sock") where orphaned(id) {
            unlink(directory.socketPath(id))
        }
        for id in directory.sessionsWith(ext: "journal") where orphaned(id) {
            if await drainJournal(id, runnerID: nil, after: 0, end: .afterEvents), orphaned(id) {
                unlink(directory.journalPath(id))
            }
        }
        for id in directory.sessionsWith(ext: "log") where byID[id] == nil && orphaned(id) {
            directory.removeLog(id)
        }
        directory.pruneBundles(keeping: [])
        if !found.isEmpty { log("agent runners: \(slots.count) reattached of \(found.count) found") }
        startReaper()
    }

    /// crowd is exiting: close every connection and leave the runners running.
    /// The next crowd reattaches.
    func detachAll() {
        detached = true
        reaper?.cancel()
        for slot in slots.values {
            slot.reconnecting?.cancel()
            slot.connection?.close()
            slot.connection = nil
            failPending(slot, "crowd is shutting down.")
            resumeWelcomeWaiters(slot, epoch: nil)
            publish(slot.session, nil)
        }
        // Forget them: a runner's exit after this is the next crowd's to see.
        slots = [:]
    }

    /// Stop the runners of sessions that were deleted or archived, or moved
    /// back to the terminal runtime, and of completed sessions once they are
    /// idle (crow#1685). Park the rest once they are idle (crow#1818). Turning
    /// the SDK runtime off stops nothing.
    private func startReaper() {
        guard reaper == nil else { return }
        let interval = timing.reaperInterval
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                await self.reap()
            }
        }
    }

    func reap() async {
        await reconcileWithoutAsking()
        for (id, slot) in slots where [.running, .reconnecting].contains(slot.state) {
            let session = await sessions.session(id)
            let retirement = Self.retirement(session)
            switch retirement {
            case .now(let why)?:
                log("agent runner for \(id.uuidString): \(why); stopping it")
                Task { try? await self.stop(session: id, reason: "stopped") }
            case .whenIdle?, .park?:
                guard idleLongEnough(slot, for: idleWindow(session, slot)) else { continue }
                if retirement == .park, let session {
                    guard await parkHold(session, slot) == nil else { continue }
                }
                // Checked again in the session's order, so a message sent
                // since keeps it.
                let token = slot.token
                Task { _ = try? await self.inOrder(id) { await self.retireIdle(id, token: token) } }
            case nil:
                break
            }
        }
    }

    /// Take back running without asking from every live session whose choice
    /// for it was turned off (crow#2039): its runner goes to `default`, now or
    /// when its turn ends, and says so. Run when the config reloads and on
    /// each reap, so a runner that didn't answer, or a config changed while
    /// crowd was away, is caught too. A stopped session needs nothing: its
    /// next start reads the choice.
    func reconcileWithoutAsking() async {
        for (id, slot) in slots where [.running, .reconnecting].contains(slot.state) {
            guard Self.harness(of: slot.record) == .opencode, let session = await sessions.session(id),
                  session.agentPermissionMode == "auto", await !sessions.runsWithoutAsking(session) else { continue }
            log("agent runner for \(id.uuidString): running without asking was turned off for it; it asks from now on")
            Task {
                do {
                    _ = try await self.inOrder(id) {
                        try await self.command(
                            id, "set_options", ["options": .object(["run_without_asking": .bool(false)])],
                            commandID: "ask-again-\(UUID().uuidString.lowercased())")
                    }
                } catch {
                    self.log("agent runner for \(id.uuidString): it wasn't told to ask again (\(error.localizedDescription)); "
                        + "trying again on the next pass")
                }
            }
        }
    }

    /// When a session's runner must go.
    enum Retirement: Equatable {
        /// At once: the session was deleted or archived, or moved to the
        /// terminal runtime. Nothing runs its agent on the SDK any more.
        case now(String)
        /// Once it is idle: the session is completed. Its agent stays open to
        /// the operator's messages, as a terminal session's does, until it
        /// has sat idle for ``Timing/completedIdle`` (crow#1685).
        case whenIdle(String)
        /// Parked once it is idle (crow#1818): the session is open. Its runner
        /// and `claude` stop to free their memory, the park is recorded on the
        /// session, and the next input that must reach the agent starts a new
        /// runner on the same conversation.
        case park
    }

    /// When a session's runner must go, nil when it may stay (the primary
    /// Manager's).
    static func retirement(_ session: Session?) -> Retirement? {
        guard let session else { return .now("the session was deleted") }
        if session.status == .archived { return .now("the session is archived") }
        if session.agentRuntime != .sdk { return .now("the session is on the terminal runtime") }
        if session.status == .completed { return .whenIdle("the session is completed") }
        // The primary Manager's agent is the one every other path types into,
        // and its "Manager process exited" flag follows its runner: never parked.
        return session.id == AppState.managerSessionID ? nil : .park
    }

    /// How long a session's runner must sit idle before it goes: not at all
    /// for an open snoozed session (crow#1828), whose runner parks as soon as
    /// the guards allow, else ``Timing/completedIdle``. One that typing
    /// started and nothing used goes sooner (``Timing/warmedIdle``).
    private func idleWindow(_ session: Session?, _ slot: Slot) -> TimeInterval {
        if Self.retirement(session) == .park && session?.isSnoozed == true { return 0 }
        return slot.warmedAt == nil ? timing.completedIdle : min(timing.warmedIdle, timing.completedIdle)
    }

    /// No turn runs, nothing waits on the operator, no Stop is in progress,
    /// no task that isn't ambient runs on past its turn (crow#1696: stopping
    /// the runner would end it), and nothing has happened for `window`: for
    /// one that typing started, no typing.
    private func idleLongEnough(_ slot: Slot, for window: TimeInterval) -> Bool {
        slot.turnState != "running" && slot.openRequests.isEmpty && slot.stop == nil && slot.liveTasks.isEmpty
            && now().timeIntervalSince(slot.warmedAt ?? slot.lastActivity) >= window
    }

    /// What keeps an idle runner from being parked (crow#1818) beyond
    /// ``idleLongEnough(_:for:)``: a wakeup or cron its agent armed in its
    /// `claude` process (``AgentArmedSchedules``), which the park would drop,
    /// a message queued for the next turn that isn't paused, an auto-respond
    /// prompt in flight or held for a reason other than the runner, or the
    /// session's SDK view open in a browser, until the runner has been idle
    /// for ``Timing/viewedIdle``. An open view doesn't keep an agent that
    /// typing started and no message used. Nil when it may park; else why not,
    /// for the log.
    private func parkHold(_ session: Session, _ slot: Slot) async -> String? {
        if slot.schedules.isArmed(at: now()) { return "a wakeup or cron its agent scheduled is still armed" }
        if let queue = session.agentQueue, !queue.paused, !queue.entries.isEmpty {
            return "a queued message waits for the next turn"
        }
        if await sessions.autoRespondKeepsRunner(session.id) { return "an auto-respond prompt is on its way" }
        if slot.warmedAt == nil, await sessions.viewers(session.id) > 0, !idleLongEnough(slot, for: timing.viewedIdle) {
            return "its SDK view is open"
        }
        return nil
    }

    /// The schedules the session's runner holds armed (crow#1818); none
    /// without a runner.
    func armedSchedules(_ id: UUID) -> AgentArmedSchedules { slots[id]?.schedules ?? AgentArmedSchedules() }

    /// What the slot's runner armed before this crowd saw its events: its
    /// stored scheduling calls since it started (crow#1818). Read before the
    /// slot connects, so no event of its own is folded in first.
    private func loadSchedules(_ slot: Slot) async {
        let calls = await sessions.scheduleCalls(slot.session)
        guard !calls.isEmpty else { return }
        slot.schedules = .folding(calls, since: slot.record.createdAt)
    }

    /// Stop a completed session's idle runner, or park an open one's
    /// (crow#1818), if it still is one. Runs in the session's order: a message sent before it went out first, and one
    /// sent while it stops waits for it, then starts a new runner.
    private func retireIdle(_ id: UUID, token: UUID) async {
        let session = await sessions.session(id)
        let retirement = Self.retirement(session)
        guard let window = slots[id].map({ idleWindow(session, $0) }) else { return }
        let why: String
        switch retirement {
        case .whenIdle(let reason)?: why = reason
        case .park?:
            why = session?.isSnoozed == true ? "the session is snoozed" : "the session is open and idle"
        case .now?, nil: return
        }
        // Nothing suspends from this check to the stop's `stopping` state.
        func stillIdle() -> Bool {
            guard let slot = slots[id], slot.token == token, [.running, .reconnecting].contains(slot.state) else {
                return false
            }
            return idleLongEnough(slot, for: window)
        }
        guard stillIdle(), let slot = slots[id] else { return }
        if retirement == .park, let session {
            guard await parkHold(session, slot) == nil, stillIdle() else { return }
            if slot.warmedAt != nil {
                // It never stopped being recorded as parked.
                log("agent runner for \(id.uuidString): the operator typed and sent nothing; parking it again")
                await stopRunner(slot, reason: "stopped")
                return
            }
            // Recorded before the runner stops, so a message that finds it
            // gone knows it was parked and starts a new one. Checked again
            // after: a message that came in meanwhile keeps the runner.
            await sessions.setParked(id, now())
            guard stillIdle() else {
                await sessions.setParked(id, nil)
                return
            }
            log("agent runner for \(id.uuidString): \(why), its agent idle for "
                + "\(Int(now().timeIntervalSince(slot.lastActivity) / 60)) minutes; parking it")
        } else {
            log("agent runner for \(id.uuidString): \(why) and its agent has been idle for "
                + "\(Int(timing.completedIdle / 60)) minutes; stopping it")
        }
        await stopRunner(slot, reason: "stopped")
    }

    /// A message or answer is on its way to the session's runner.
    private func noteActivity(_ id: UUID) {
        slots[id]?.lastActivity = now()
        if slots[id]?.warmedAt != nil { slots[id]?.warmedAt = now() }
    }

    // MARK: - Ordering

    private func inOrder<T: Sendable>(_ id: UUID, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tails[id]
        let task = Task<T, Error> {
            await previous?.value
            return try await op()
        }
        tails[id] = Task { _ = try? await task.value }
        return try await task.value
    }

    // MARK: - Start

    /// `warming`: for the operator's typing (``warmNow(_:)``), not for input.
    /// The session stays recorded as parked until something uses the runner.
    private func startNow(_ id: UUID, warming: Bool = false) async throws -> AgentRunnerInfo {
        if let slot = slots[id] {
            switch slot.state {
            case .running, .replacing:
                // A runner that outlived the session's agent change finishes
                // its turn and goes; the next runner starts the agent the
                // session runs now, or the session goes to a terminal if the
                // SDK runtime refuses it (crow#1875). One already being
                // replaced (another protocol) only needs the second part.
                if let why = Self.agentChange(slot.record, session: await sessions.session(id)) {
                    if slot.state == .running {
                        log("agent runner for \(id.uuidString): \(why); replacing it once idle")
                        replaceWhenIdle(slot)
                    }
                    slot.replacesAnotherAgent = true
                }
                return info(slot)
            case .starting, .reconnecting:
                return info(slot)
            case .stopping, .stopped:
                guard await waitExit(slot, timing.startWait) else {
                    throw AgentRuntimeError.refused("The session's previous runner is still stopping. Try again in a moment.")
                }
                await handleExit(slot, status: nil)
            }
        }
        let (session, tools) = try await checkGates(id)
        do {
            try directory.ensure()
        } catch {
            throw AgentRuntimeError.refused(error.localizedDescription)
        }
        var adopted: Slot?
        if let leftover = directory.readRecord(id) {
            // A runner no slot tracks: one a reattach couldn't verify, or one
            // left by a crowd that died mid-spawn.
            adopted = await adopt(id, record: leftover)
        } else if FileManager.default.fileExists(atPath: directory.recordPath(id)) {
            directory.removeRunnerFiles(id)
        }
        let started: AgentRunnerInfo
        if let adopted {
            if warming { adopted.warmedAt = now() }
            started = info(adopted)
        } else {
            started = try await spawn(session, tools: tools, warming: warming)
        }
        if warming { return started }
        // A runner runs again: the park is over (crow#1818).
        if session.agentParkedAt != nil { await sessions.setParked(id, nil) }
        // So is a crash limit's stop: nothing of Crow's own starts one of those.
        if session.agentCrashStoppedAt != nil { await sessions.setCrashStopped(id, nil) }
        return started
    }

    private func checkGates(_ id: UUID) async throws -> (Session, Tools) {
        guard await sessions.flagEnabled() else {
            throw AgentRuntimeError.refused(
                "The SDK runtime is off. Turn it on in Settings → Experimental, or with crow agents set --sdk-runtime true.")
        }
        guard let session = await sessions.session(id) else {
            throw AgentRuntimeError.refused("No session \(id.uuidString).")
        }
        guard session.agentRuntime == .sdk else {
            throw AgentRuntimeError.refused("Session \(session.name) runs on the terminal runtime, not the SDK runtime.")
        }
        // Work sessions (#1622), reviews (#1635), scheduled job runs (#1633)
        // and Managers (crow#1634) on Claude Code, Codex and OpenCode
        // (crow#2037, crow#2039), and work sessions on Grok Build
        // (crow#2042) and Antigravity (crow#2044). The same predicate the create paths use.
        guard SDKRuntimeSettings.supportedKinds.contains(session.kind) else {
            throw AgentRuntimeError.refused(
                "SDK runtime supports \(SDKRuntimeSettings.supportedKindsDescription) only in this release.")
        }
        guard let harness = AgentRuntimeHarness(agent: session.agentKind),
              SDKRuntimeSettings.supports(agent: session.agentKind, kind: session.kind) else {
            let why = SDKRuntimeSettings.refusal(agent: session.agentKind, kind: session.kind)?
                .localizedDescription ?? "The SDK runtime doesn't run \(session.agentKind.rawValue)."
            throw AgentRuntimeError.refused("Session \(session.name) can't start on the SDK runtime. \(why)")
        }
        // A completed session starts: its agent stays open to the operator's
        // messages, as a terminal session's does (crow#1685). The paths that
        // start runners on their own (recovery, Managers, reviews, job runs)
        // skip completed sessions themselves.
        if session.status == .archived {
            throw AgentRuntimeError.refused(AgentInputError.archivedMessage(name: session.name, id: id))
        }
        switch await sessions.terminalAgent(id) {
        case .none: break
        case .live:
            throw AgentRuntimeError.refused(
                "An agent is running in session \(session.name)'s terminal. A session runs one agent: exit it first.")
        case .unknown:
            // Starting anyway could put two agents on one transcript.
            throw AgentRuntimeError.refused(
                "Crow couldn't read session \(session.name)'s terminal panes, so it can't tell whether an agent "
                    + "is running in one. Try again in a moment.")
        }
        try await openEventStore()
        switch await tools(harness) {
        case .success(let tools): return (session, tools)
        case .failure(let error): throw error
        }
    }

    /// The runner bundle's folder name: its SDK version and a hash of the
    /// runner script, so a rebuilt bundle never reuses an older copy.
    static func bundleVersion(_ bundle: AgentRuntimeBundle) -> String {
        let data = (try? Data(contentsOf: bundle.runnerScript)) ?? Data()
        let hash = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
        return "\(bundle.versions.sdkVersion)-\(hash)"
    }

    private func spawn(_ session: Session, tools: Tools, warming: Bool) async throws -> AgentRunnerInfo {
        let id = session.id
        let socket = directory.socketPath(id)
        do {
            try AgentRunnerDirectory.checkSocketPath(socket)
        } catch {
            throw AgentRuntimeError.refused(error.localizedDescription)
        }
        // Events a previous runner left that the sink couldn't take yet: a new
        // runner journals to the same file, so they are stored first.
        if FileManager.default.fileExists(atPath: directory.journalPath(id)) {
            guard await drainJournal(id, runnerID: nil, after: 0, end: .afterEvents) else {
                throw AgentRuntimeError.unavailable(
                    "Crow couldn't store the events session \(session.name)'s previous runner left. Try again.")
            }
            unlink(directory.journalPath(id))
        }
        guard let cwd = await sessions.prepareLaunch(id) else {
            throw AgentRuntimeError.refused("Session \(session.name) has no worktree to run in.")
        }
        let environment = await sessions.environment(id)
        if let refusal = await sessions.startRefusal(id, environment) {
            throw AgentRuntimeError.refused("Session \(session.name) can't start on the SDK runtime. \(refusal)")
        }
        let withoutAsking = await sessions.runsWithoutAsking(session)
        let mode: String
        if let stored = session.agentPermissionMode, AgentRuntimePermissionMode.all.contains(stored) {
            mode = stored
        } else {
            mode = AgentRuntimePermissionMode.initial(
                for: session.kind, coderViewAutoPermissionMode: await sessions.coderViewAutoPermissionMode(),
                reviewAutoPermissionMode: await sessions.reviewAutoPermissionMode(),
                managerAutoPermissionMode: await sessions.managerAutoPermissionMode(), withoutAsking: withoutAsking)
            // A mode the agent lacks (`auto` on OpenCode without the operator's
            // choice, crow#2039, on Grok Build, crow#2042, or on Antigravity, crow#2044) goes to the runner as asked: it starts in
            // `default` and says so in the view, and that notice's mode is the
            // one kept.
            if AgentRuntimePermissionMode.modes(for: session.agentKind, withoutAsking: withoutAsking).contains(mode) {
                await sessions.setPermissionMode(id, mode)
            }
        }
        let version = Self.bundleVersion(tools.bundle)
        var record = AgentRunnerRecord(
            sessionID: id, runnerID: AgentRunnerRecord.newRunnerID(), pid: nil, processStartTime: nil,
            protocolVersion: tools.bundle.versions.runnerProtocol ?? Self.runnerProtocols.upperBound,
            bundleVersion: version, nodeVersion: tools.nodeVersion, sdkVersion: tools.bundle.versions.sdkVersion,
            claudeVersion: tools.harness == .claude ? tools.binaryVersion : nil,
            codexVersion: tools.harness == .codex ? tools.binaryVersion : nil,
            opencodeVersion: tools.harness == .opencode ? tools.binaryVersion : nil,
            grokVersion: tools.harness == .grok ? tools.binaryVersion : nil,
            antigravityVersion: tools.harness == .antigravity ? tools.binaryVersion : nil,
            harness: tools.harness.rawValue, createdAt: now())
        // The record first: it names the bundle folder before it exists, so
        // a prune never takes a copy a runner is about to start from.
        do {
            try directory.createRecord(record)
        } catch {
            throw AgentRuntimeError.refused(error.localizedDescription)
        }
        let script: String
        do {
            script = try directory.installBundle(from: tools.bundle, version: version)
        } catch {
            directory.removeRunnerFiles(id)
            throw AgentRuntimeError.refused(error.localizedDescription)
        }
        directory.rotateLogIfNeeded(id)

        let slot = Slot(session: id, record: record, state: .starting, spawned: true, at: now())
        slot.connecting = true
        if warming { slot.warmedAt = now() }
        slots[id] = slot
        publish(slot)
        await loadSchedules(slot)
        let token = slot.token
        var launch = AgentRunnerLaunch(
            executable: tools.nodePath,
            arguments: [script, "--session", id.uuidString, "--socket", socket, "--record", directory.recordPath(id)],
            environment: environment, logPath: directory.logPath(id), workingDirectory: directory.root.path)
        // A runner that relays to the gateway keeps the key to itself. Codex is
        // started with it, so its runner is too.
        if AgentRuntimeEnvironment.relayAgentName(session.agentKind) != nil {
            launch.hide(AgentRuntimeEnvironment.codexSecretVariables)
        }
        let pid: Int32
        do {
            pid = try host.launch(launch) { [weak self] status in
                Task { await self?.childExited(id, token: token, status: status) }
            }
        } catch {
            slots[id] = nil
            publish(id, nil)
            directory.removeRunnerFiles(id)
            // Typing never counts toward the crash limit; the message's own start does.
            if !warming { noteFailureLater(id, "The runner didn't start: \(error.localizedDescription)") }
            throw AgentRuntimeError.refused("Can't start the runner: \(error.localizedDescription)")
        }
        record.pid = pid
        record.processStartTime = host.startTime(pid)
        slot.record = record
        do {
            try directory.replaceRecord(record)
        } catch {
            log("WARNING: agent runner for \(id.uuidString): \(error.localizedDescription)")
        }
        log("agent runner for \(id.uuidString) started (pid \(pid), runner \(record.runnerID), bundle \(version))")

        let connected = await connectNew(slot, socket: socket)
        slot.connecting = false
        guard let welcome = connected else {
            if !slot.exited {
                slot.expectedExit = true
                await terminate(slot)
                await handleExit(slot, status: nil)
                if !warming { noteFailureLater(id, "The runner never answered on its socket.") }
            }
            throw AgentRuntimeError.unavailable(
                "The SDK runtime didn't come up for \(session.name). See \(directory.logPath(id)).")
        }
        guard welcome.runnerID == record.runnerID, welcome.pid == pid else {
            slot.expectedExit = true
            await terminate(slot)
            await handleExit(slot, status: nil)
            throw AgentRuntimeError.unavailable("Another process answered on the runner's socket.")
        }
        // A runner build that can't start the session's harness (crow#1872).
        // One older than crow#1868 lists none and starts Claude only.
        if let refusal = Self.harnessRefusal(tools.harness, welcome: welcome) {
            await stopRunner(slot, reason: "stopped")
            throw AgentRuntimeError.refused(refusal)
        }

        let options = await startOptions(session, cwd: cwd, mode: mode, tools: tools, withoutAsking: withoutAsking)
        do {
            // A review's runner loads none of the clone's config, always:
            // without the isolation option from crowd nothing keeps it out,
            // so the start goes no further.
            if session.kind == .review, let refusal = Self.reviewOptionsRefusal(tools.harness, options: options) {
                throw AgentRuntimeError.refused(refusal)
            }
            let reply = try await command(id, "start", ["options": .object(options)], commandID: "start-\(record.runnerID)")
            // A runner that doesn't report the isolation it applied is older
            // than this crowd and would load the clone's config: never run a
            // review on it.
            if let refusal = Self.reviewReplyRefusal(options: options, reply: reply) {
                throw AgentRuntimeError.refused(refusal)
            }
        } catch {
            await stopRunner(slot, reason: "stopped")
            throw error
        }
        if slot.state == .starting { setState(slot, .running) }
        return info(slot)
    }

    /// The settings sources every review runner starts with (#1635).
    static let reviewSettingSources = JSONValue.array(ReviewSDKLaunch.settingSources.map { .string($0) })

    /// Why a review's runner can't start on `options`, nil when they keep
    /// the clone's config out: Claude Code's user-only settings sources
    /// (#1635), Codex's and OpenCode's `review_isolation` (crow#1875,
    /// crow#2039). Grok Build (crow#2042), Antigravity (crow#2044) and any
    /// other harness have no isolation Crow knows, so their reviews never start.
    static func reviewOptionsRefusal(_ harness: AgentRuntimeHarness, options: [String: JSONValue]) -> String? {
        let isolated: Bool
        switch harness {
        case .claude: isolated = options["setting_sources"] == reviewSettingSources
        case .codex, .opencode: isolated = options["review_isolation"] == .bool(true)
        case .grok, .antigravity, .unknown: isolated = false
        }
        guard !isolated else { return nil }
        return "Crow couldn't build this review's runner options, so it won't start a runner that could load "
            + "the pull request's own config."
    }

    /// Why a runner's `start` reply can't run a review, nil when it reports
    /// the isolation crowd asked for: the settings sources it applied
    /// (Claude Code), or `review_isolation: true` (Codex, OpenCode). A runner that
    /// doesn't say is older than this crowd and would load the clone's config.
    static func reviewReplyRefusal(options: [String: JSONValue], reply: [String: JSONValue]) -> String? {
        let sources = options["setting_sources"].map { reply["setting_sources"] == $0 } ?? true
        let isolation = options["review_isolation"] == .bool(true) ? reply["review_isolation"] == .bool(true) : true
        guard !sources || !isolation else { return nil }
        return "The SDK runtime bundle is older than crowd and can't keep a review's clone config out. "
            + "Rebuild it (make daemon) or reinstall Crow."
    }

    /// One `usage.updated` rate limit, as the contract carries it.
    static func rateLimit(_ value: JSONValue) -> AgentRuntimeRateLimit? {
        guard let o = value.objectValue, let window = o["window"]?.stringValue, !window.isEmpty else { return nil }
        let status = o["status"]?.stringValue.map { AgentRateLimitStatus(rawValue: $0) } ?? .unknown("")
        let used = o["used_percent"]?.doubleValue ?? o["used_percent"]?.intValue.map(Double.init)
        return AgentRuntimeRateLimit(
            window: window, status: status, usedPercent: used, resetsAt: o["resets_at"]?.stringValue,
            observedAt: o["observed_at"]?.stringValue)
    }

    /// The harness a runner runs, as its record names it (crow#2037). One a
    /// newer crowd started may be `unknown` here, and matches no session. A
    /// record from before crow#2037 names none: it ran Codex when it names a
    /// `codex` (crow#1872), else Claude Code, the only two there were.
    static func harness(of record: AgentRunnerRecord) -> AgentRuntimeHarness {
        if let named = record.harness { return AgentRuntimeHarness(rawValue: named) }
        return record.codexVersion != nil ? .codex : .claude
    }

    /// Why a runner can't go on serving `session`, nil when it can: it runs
    /// another harness than the session's agent now. Only the primary
    /// Manager's agent changes under a live runner (its setting,
    /// `reconcilePrimaryManagerAgentKind`); a handoff leaves the SDK first.
    static func agentChange(_ record: AgentRunnerRecord, session: Session?) -> String? {
        guard let session else { return nil }
        let runs = harness(of: record)
        guard session.sdkHarness != runs else { return nil }
        return "it runs \(runs.rawValue), and session \(session.name) now runs \(session.agentKind.rawValue)"
    }

    /// Why a runner that sent `welcome` can't start `harness`, nil when it
    /// can (crow#1872). A runner older than crow#1868 lists no harnesses and
    /// starts Claude only.
    static func harnessRefusal(_ harness: AgentRuntimeHarness, welcome: RunnerWelcome) -> String? {
        let listed = AgentRuntimeHarness.runnerHarnesses(welcome.harnesses)
        guard !listed.contains(harness.rawValue) else { return nil }
        // The host check passed, so the bundle's versions.json listed the
        // harness: the runner that answered is another build than it says.
        return AgentRuntimeHarness.runnerRefusal(harness, runs: listed)
            + " Its bundle and versions.json disagree: rebuild the runtime bundle (make daemon), or reinstall Crow."
    }

    /// The `start` options for `session`'s runner.
    ///
    /// Every harness gets `cwd`, `harness`, the permission mode, `resume`
    /// (the session's conversation id: Claude's SDK session id, Codex's
    /// thread id, OpenCode's, Grok Build's and Antigravity's session ids), the model and effort chosen for the
    /// session when its harness takes them, and `import_history` when the
    /// store holds nothing of the conversation it resumes (crow#1686; Codex's
    /// since crow#1874; OpenCode's runner can't read it back, and says so).
    /// Then each harness's own:
    ///
    /// - **Claude Code** (crow#1618): its executable as `claude`, which every
    ///   runner reads, so a bundle older than crow#1868 still starts;
    ///   `prompt_suggestions` and `additional_directories`.
    /// - **Codex** (crow#1872): its executable as `binary`; an extra
    ///   Manager's development root as `writable_roots` (crow#1875), Codex's
    ///   form of `additional_directories`; and what `sessions.startOptions`
    ///   adds for it (`gateway`, ADR 0042 decision 3; a review's
    ///   `review_isolation`, crow#1875).
    /// - **OpenCode** (crow#2037): its executable as `binary`; an extra
    ///   Manager's development root as `writable_roots`, as Codex's;
    ///   `run_without_asking` for a job or a Manager, only with the operator's
    ///   choice for its kind (crow#2039); and what `sessions.startOptions` adds
    ///   for it (`gateway`, `exclude_env`, a review's `review_isolation`). Its
    ///   runner refuses Claude Code's own options.
    /// - **Grok Build** (crow#2042): its executable as `binary`, and what
    ///   `sessions.startOptions` adds for it (`gateway`, `exclude_env`). It
    ///   runs work sessions only, so none of the options above that a
    ///   Manager, a job or a review adds.
    /// - **Antigravity** (crow#2044): the same, and never a `gateway`: a
    ///   workspace that has one is refused (`sessions.startRefusal`).
    /// - **A harness this crowd doesn't know** gets none: `tools(harness)`
    ///   refuses it before this.
    ///
    /// What `sessions.startOptions` adds (a review's settings sources and
    /// flag settings, #1635; a Codex session's gateway route) never replaces
    /// the fields above.
    private func startOptions(
        _ session: Session, cwd: String, mode: String, tools: Tools, withoutAsking: Bool
    ) async -> [String: JSONValue] {
        let id = session.id
        var options: [String: JSONValue] = [
            "cwd": .string(cwd), "harness": .string(tools.harness.rawValue), "permission_mode": .string(mode),
        ]
        // Resume by the session's conversation id, never `continue`: that
        // picks whichever conversation last ran in the worktree.
        let resume = session.harnessConversationID.flatMap { $0.isEmpty ? nil : $0 }
        if let resume { options["resume"] = .string(resume) }
        // The model and effort chosen for this session (crow#1631); unset,
        // the runner runs the harness's defaults, as the terminal launch does.
        // Only those chosen for the agent it runs now: after a handoff, the
        // other harness's choice stays behind (crow#1872).
        if let model = session.currentAgentModel, !model.isEmpty { options["model"] = .string(model) }
        if let effort = session.currentAgentEffort,
           AgentComposerOptions.effortProblem(effort, agent: session.agentKind) == nil {
            options["effort"] = .string(effort)
        }
        // A conversation the store has nothing of (a session switched from
        // the terminal): the runner reads its earlier turns back, Claude's
        // from the transcript (crow#1686), Codex's from Codex with
        // `thread/turns/list` (crow#1874), so the view starts with them.
        // Never once the store has items: that would draw them twice.
        if resume != nil, await !sink.hasItems(session: id) { options["import_history"] = .bool(true) }
        switch tools.harness {
        case .codex, .opencode:
            options["binary"] = .string(tools.binaryPath)
            let extra = await sessions.additionalDirectories(id)
            if !extra.isEmpty { options["writable_roots"] = .array(extra.map { .string($0) }) }
            if tools.harness == .opencode, withoutAsking { options["run_without_asking"] = .bool(true) }
        case .grok, .antigravity:
            options["binary"] = .string(tools.binaryPath)
        case .unknown:
            break
        case .claude:
            options["claude"] = .string(tools.binaryPath)
            // Suggested next messages (#1734), always sent so the runner never
            // guesses. Read per start: a change applies to runners started after it.
            options["prompt_suggestions"] = .bool(await sessions.promptSuggestions())
            let extra = await sessions.additionalDirectories(id)
            if !extra.isEmpty { options["additional_directories"] = .array(extra.map { .string($0) }) }
        }
        for (key, value) in await sessions.startOptions(id) where options[key] == nil { options[key] = value }
        return options
    }

    /// Connect to a runner that was just spawned: it listens once Node is up.
    private func connectNew(_ slot: Slot, socket: String) async -> RunnerWelcome? {
        let deadline = ContinuousClock.now + timing.startConnect
        while ContinuousClock.now < deadline {
            if slot.exited || detached { return nil }
            if let connection = try? host.connect(socket) {
                let epoch = attach(slot, connection)
                if let welcome = await greet(slot, epoch: epoch, timeout: timing.welcome) { return welcome }
                connection.close()
            }
            try? await Task.sleep(for: timing.poll)
        }
        return nil
    }

    // MARK: - Reattach

    private func reattach(_ id: UUID, record: AgentRunnerRecord?, session: Session?) async {
        guard let record, record.sessionID == id else {
            log("agent runner for \(id.uuidString): its record doesn't parse; removing it")
            directory.removeRunnerFiles(id)
            return
        }
        // A `start` that ran first already took this session over, or replaced
        // the runner this scan found.
        if slots[id] != nil { return }
        guard directory.readRecord(id)?.runnerID == record.runnerID else { return }
        guard let slot = await adopt(id, record: record) else { return }
        // A runner that outlived a park crowd recorded and didn't see through
        // (crowd exited first) runs on, so the session isn't parked
        // (crow#1818). One found shutting down finishes the park.
        if session?.agentParkedAt != nil, slot.state != .stopping { await sessions.setParked(id, nil) }
        if session?.agentCrashStoppedAt != nil, slot.state != .stopping { await sessions.setCrashStopped(id, nil) }
        switch Self.retirement(session) {
        case .now(let why)?:
            log("agent runner for \(id.uuidString): \(why); stopping it")
            await stopRunner(slot, reason: "stopped")
        case .whenIdle?:
            // The reaper stops it once it is idle (crow#1685). One from
            // another crowd version finishes its turn and goes, and isn't
            // replaced: the operator's next message starts a new one.
            if slot.state == .replacing { slot.replaceAfterExit = false }
        case .park?, nil:
            // An open session's runner from another crowd version is
            // replaced, and the reaper parks it once idle (crow#1818).
            break
        }
    }

    /// Take over a runner from its record: check it is alive and is the
    /// process the record names, connect, and check its welcome. Returns its
    /// slot, or nil after clearing what it left.
    private func adopt(_ id: UUID, record: AgentRunnerRecord) async -> Slot? {
        let socket = directory.socketPath(id)
        var record = record
        if let pid = record.pid {
            // A pid that is gone, or now another process (its start time
            // differs), is never signalled: only its files go.
            guard host.isAlive(pid), let started = host.startTime(pid),
                  record.processStartTime == nil || record.processStartTime == started else {
                log("agent runner for \(id.uuidString): pid \(pid) is gone or reused; clearing its files")
                // From the last event the sink has, as `handleExit` does: one
                // stored whose ack never reached the journal isn't stored twice.
                // It died while crowd was away, so nothing saw it go: its
                // `session.ended` follows, as `handleExit` writes one.
                let after = await sink.lastStoredSeq(session: id, runnerID: record.runnerID)
                let drained = await drainJournal(id, runnerID: record.runnerID, after: after, end: .always)
                directory.removeRunnerFiles(id, keepJournal: !drained)
                return nil
            }
        }
        let slot = Slot(session: id, record: record, state: .reconnecting, spawned: false, at: now())
        slot.connecting = true
        defer { slot.connecting = false }
        slots[id] = slot
        publish(slot)
        await loadSchedules(slot)

        var welcome: RunnerWelcome?
        let deadline = ContinuousClock.now + timing.welcome
        while welcome == nil, ContinuousClock.now < deadline, !detached {
            if let connection = try? host.connect(socket) {
                let epoch = attach(slot, connection)
                let left = deadline - ContinuousClock.now
                welcome = await greet(slot, epoch: epoch, timeout: max(left, .milliseconds(1)))
                if welcome == nil { connection.close() }
            } else {
                try? await Task.sleep(for: timing.poll)
            }
            if let pid = record.pid, !host.isAlive(pid) { break }
        }

        guard let welcome, welcome.runnerID == record.runnerID, record.pid == nil || welcome.pid == record.pid else {
            slot.connection?.close()
            slot.expectedExit = true
            if welcome != nil {
                // Something else answers on this socket: not this runner.
                log("agent runner for \(id.uuidString): the socket answers as another runner; clearing its files")
                slot.exited = true
            } else if record.pid != nil, !processAlive(slot) {
                log("agent runner for \(id.uuidString) exited before it answered")
                slot.exited = true
            } else if record.pid != nil {
                log("agent runner for \(id.uuidString): no answer in \(timing.welcome); killing it")
                await terminate(slot)
            } else {
                // Spawn never finished; nothing to signal.
                slot.exited = true
            }
            await handleExit(slot, status: nil)
            return nil
        }
        if record.pid == nil {
            record.pid = welcome.pid
            record.processStartTime = host.startTime(welcome.pid)
            slot.record = record
            try? directory.replaceRecord(record)
        }
        // Not recorded when the session runs another agent now
        // (`recordConversationID`, crow#1875).
        if let conversation = welcome.sdkSessionID { await noteConversation(slot, conversation) }
        let agentChange = Self.agentChange(record, session: await sessions.session(id))

        if !Self.runnerProtocols.contains(welcome.protocolVersion) {
            // A runner from another crowd version: it finishes what it is
            // doing, then a fresh runner resumes the conversation by id. One
            // that also outlived the session's agent change falls back to the
            // terminal when the new agent's is refused, as below.
            log("agent runner for \(id.uuidString) speaks protocol \(welcome.protocolVersion), "
                + "not \(Self.runnerProtocols); replacing it once idle")
            replaceWhenIdle(slot)
            slot.replacesAnotherAgent = agentChange != nil
            return slot
        }
        if !welcome.started {
            // crowd died before it sent `start`: nothing to resume.
            log("agent runner for \(id.uuidString) was never started; stopping it")
            await stopRunner(slot, reason: "stopped")
            return nil
        }
        if !welcome.closing, let why = agentChange {
            // The primary Manager's agent changed while this runner lived
            // (crow#1875): it finishes what it is doing, then a fresh runner
            // starts the agent the session runs now, with its own conversation.
            log("agent runner for \(id.uuidString): \(why); replacing it once idle")
            replaceWhenIdle(slot)
            slot.replacesAnotherAgent = true
            return slot
        }
        if !welcome.closing, Self.harness(of: record) == .opencode, !welcome.refusesHostedModel {
            // An older build would go on sending this session's prompts to a
            // free model OpenCode hosts, with no model chosen. It takes no
            // new message from here on; whatever the session's model is now,
            // it could be put back to the default later.
            log("agent runner for \(id.uuidString): it is from before Crow refused OpenCode's hosted model; replacing it once idle")
            replaceWhenIdle(slot)
            return slot
        }
        setState(slot, welcome.closing ? .stopping : .running)
        if welcome.closing {
            // Found mid-shutdown: see it out as `stop` would, after whatever
            // runs in this session's queue now.
            slot.expectedExit = true
            let token = slot.token
            Task { [weak self] in
                guard let self else { return }
                _ = try? await self.inOrder(id) { [weak self] in await self?.finishClosing(id, token: token) }
            }
        }
        log("agent runner for \(id.uuidString) reattached (pid \(welcome.pid), runner \(welcome.runnerID))")
        return slot
    }

    /// A runner adopted while it was already shutting down: wait for its
    /// exit (it goes once crowd has acked its last events), kill it after the
    /// stop window, then clear it.
    private func finishClosing(_ id: UUID, token: UUID) async {
        guard let slot = slots[id], slot.token == token, slot.state == .stopping, !slot.exitHandled else { return }
        if !(await waitExit(slot, timing.stopWait)) {
            log("agent runner for \(id.uuidString) didn't finish shutting down in \(timing.stopWait); killing it")
            await terminate(slot)
        }
        await handleExit(slot, status: nil)
    }

    // MARK: - Connections

    private func attach(_ slot: Slot, _ connection: any AgentRunnerConnection) -> Int {
        slot.connection?.close()
        slot.epoch += 1
        let epoch = slot.epoch
        slot.connection = connection
        let id = slot.session
        let token = slot.token
        Task { [weak self] in
            for await frame in connection.frames {
                await self?.received(frame, session: id, token: token, epoch: epoch)
            }
            await self?.connectionClosed(session: id, token: token, epoch: epoch)
        }
        return epoch
    }

    /// Say hello, with the last event the sink stored, and wait for the welcome.
    private func greet(_ slot: Slot, epoch: Int, timeout: Duration) async -> RunnerWelcome? {
        let stored = await sink.lastStoredSeq(session: slot.session, runnerID: slot.record.runnerID)
        slot.committed = max(slot.committed, stored)
        slot.stored = max(slot.stored, slot.committed)
        slot.reserved = max(slot.reserved, slot.stored)
        guard slot.epoch == epoch, let connection = slot.connection else { return nil }
        do {
            try connection.send([
                "type": .string("hello"), "protocol": .int(Self.runnerProtocols.upperBound),
                "crowd_version": .string(crowdVersion), "ack_through": .int(slot.committed),
            ])
        } catch {
            return nil
        }
        slot.ackEpoch = epoch
        slot.ackSent = slot.committed
        if slot.welcomeEpoch == epoch, let welcome = slot.welcome { return welcome }
        let id = slot.session
        let token = slot.token
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.welcomeTimedOut(session: id, token: token, epoch: epoch)
        }
        return await withCheckedContinuation { continuation in
            slot.welcomeWaiters.append((epoch, continuation))
        }
    }

    private func welcomeTimedOut(session: UUID, token: UUID, epoch: Int) {
        guard let slot = slots[session], slot.token == token else { return }
        resumeWelcomeWaiters(slot, epoch: epoch)
    }

    /// Resume welcome waiters with nothing: those of `epoch`, or all.
    private func resumeWelcomeWaiters(_ slot: Slot, epoch: Int?) {
        let (matching, rest) = slot.welcomeWaiters.reduce(into: ([CheckedContinuation<RunnerWelcome?, Never>](), [(epoch: Int, continuation: CheckedContinuation<RunnerWelcome?, Never>)]())) {
            if epoch == nil || $1.epoch == epoch { $0.0.append($1.continuation) } else { $0.1.append($1) }
        }
        slot.welcomeWaiters = rest
        for continuation in matching { continuation.resume(returning: nil) }
    }

    private func received(_ frame: [String: JSONValue], session: UUID, token: UUID, epoch: Int) async {
        guard let slot = slots[session], slot.token == token, slot.epoch == epoch else { return }
        switch frame["type"]?.stringValue {
        case "welcome":
            guard let welcome = RunnerWelcome(frame) else { return }
            slot.welcome = welcome
            slot.welcomeEpoch = epoch
            slot.turnState = welcome.turnState
            slot.openRequests = Set(welcome.pendingRequests)
            // The events resent after the welcome bring it up to date.
            slot.liveTasks = Set(welcome.liveTasks)
            let waiting = slot.welcomeWaiters.filter { $0.epoch == epoch }
            slot.welcomeWaiters.removeAll { $0.epoch == epoch }
            for waiter in waiting { waiter.continuation.resume(returning: welcome) }
            // Commands sent before the connection dropped: the runner answers
            // a repeated id with its first answer.
            for pending in slot.pending.values { try? slot.connection?.send(pending.frame) }
            // A commit that landed since the hello, and anything the sink
            // still holds from the last connection (a commit that failed).
            sendAck(slot)
            if slot.stored > slot.committed {
                let id = slot.session
                Task { [sink] in try? await sink.flush(session: id) }
            }
            publish(slot)
        case "event":
            guard slot.failedEpoch != epoch else { return }
            await storeEvent(slot, frame, epoch: epoch)
        case "result":
            guard let id = frame["command_id"]?.stringValue, let pending = slot.pending.removeValue(forKey: id) else { return }
            for waiter in pending.waiters {
                if frame["ok"]?.boolValue == true {
                    waiter.resume(returning: frame)
                } else {
                    waiter.resume(throwing: AgentRuntimeError.runnerFailed(
                        frame["error"]?.stringValue ?? "The runner refused the command."))
                }
            }
        default:
            break
        }
    }

    /// Hand one event to the sink, in order. It is acked once the sink
    /// reports it committed (`committed`).
    private func storeEvent(_ slot: Slot, _ frame: [String: JSONValue], epoch: Int) async {
        guard let seq = frame["runner_seq"]?.intValue, let eventID = frame["event_id"]?.stringValue,
              let event = frame["event"] else { return }
        // The last connection may still be handing this one over. Wait for
        // it, so hand-overs stay in order and none is made twice.
        while seq > slot.stored, seq <= slot.reserved {
            await withCheckedContinuation { slot.storeWaiters.append($0) }
        }
        guard seq > slot.reserved else { return }
        slot.reserved = seq
        await sink.submit(AgentRuntimeStoredEvent(
            sessionID: slot.session, eventID: eventID, runnerID: slot.record.runnerID, runnerSeq: seq, event: event))
        slot.stored = max(slot.stored, seq)
        wakeStoreWaiters(slot)
        await observe(slot, event)
    }

    /// The sink committed a batch, or failed to (crow#1620). A commit acks
    /// the runner through the last event it stored. A failure acks nothing
    /// more on this connection: crowd reconnects, backing off by the failures
    /// in a row, and the runner resends from the last stored event while the
    /// sink commits what it holds again.
    private func committed(_ commit: AgentRuntimeCommit) {
        guard let slot = slots[commit.sessionID] else { return }
        if let why = commit.error {
            slot.storeFailures += 1
            guard slot.connection != nil, slot.failedEpoch != slot.epoch else { return }
            log("agent runner for \(slot.session.uuidString): events weren't stored (\(why)); "
                + "reconnecting to get them again")
            slot.failedEpoch = slot.epoch
            slot.connection?.close()
            return
        }
        guard let through = commit.ackThrough[slot.record.runnerID] else { return }
        slot.storeFailures = 0
        slot.committed = max(slot.committed, through)
        sendAck(slot)
    }

    /// Ack what the sink committed, on the current connection once the
    /// runner has welcomed it.
    private func sendAck(_ slot: Slot) {
        guard slot.greeted, slot.ackEpoch == slot.epoch, slot.failedEpoch != slot.epoch,
              slot.committed > slot.ackSent else { return }
        slot.ackSent = slot.committed
        try? slot.connection?.send(["type": .string("ack"), "through": .int(slot.committed)])
    }

    private func wakeStoreWaiters(_ slot: Slot) {
        let waiters = slot.storeWaiters
        slot.storeWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// What crowd tracks from the runtime events: the conversation id, the
    /// turn, open requests, and Claude Code start failures. The runner's
    /// translator opens a turn only once the last one closed, so these two
    /// events are the turn's whole state.
    private func observe(_ slot: Slot, _ event: JSONValue) async {
        guard let e = event.objectValue else { return }
        slot.lastActivity = now()
        let payload = e["payload"]?.objectValue ?? [:]
        let type = e["type"]?.stringValue ?? ""
        // An earlier turn read back from the transcript (crow#1686) ran before
        // the switch: nothing runs, no queued message waits on it, and how it
        // ended says nothing about the runner now.
        if type.hasPrefix("turn."), payload["imported"]?.boolValue == true { return }
        switch type {
        case "session.started":
            if let id = payload["conversation_id"]?.stringValue { await noteConversation(slot, id) }
            if let model = payload["model"]?.stringValue, !model.isEmpty { slot.model = model }
            // Claude Code runs: read its models now (crow#1631), so this
            // session's own list is known after it stops. Reading never
            // starts it. A read waits on a runner answer this event loop
            // reads, so it goes on its own task.
            if slot.catalog == nil {
                let id = slot.session
                Task { _ = try? await self.catalog(session: id) }
            }
        case "turn.started":
            slot.turnState = "running"
            // A turn nobody sent a message for (a hook started it): it is in use.
            await warmedIsUsed(slot.session)
        case "turn.completed":
            let status = payload["status"]?.stringValue ?? "completed"
            slot.turnState = status == "interrupted" ? "interrupted" : "idle"
            // The turn ended, so the Stop did what it could (crow#1631).
            slot.stop = nil
            noteTurnLimit(slot, payload)
            // The message queue (crow#1631) holds after a turn that didn't
            // complete, before the board says the turn is over: a status
            // change could otherwise send the queue's head first. A completed
            // turn sends the head, which waits on a runner answer this event
            // loop reads, so it goes on its own task.
            let turnCompleted = sessions.turnCompleted
            let id = slot.session
            if status != "completed" { await turnCompleted(id, status) }
            publish(slot)
            if status == "completed" { Task { await turnCompleted(id, status) } }
            return
        case "usage.updated":
            if let context = payload["context"]?.objectValue, let used = context["used_tokens"]?.intValue {
                slot.context = AgentContextUsage(
                    usedTokens: used, windowTokens: context["window_tokens"]?.intValue ?? slot.context?.windowTokens)
            }
            // Nothing rejected any more: the limit has lifted.
            let limits = payload["rate_limits"]?.arrayValue ?? []
            // A Codex session's windows are its account's (crow#1875): the
            // host's runtime status shows the newest of each. Each is dated
            // when Codex reported it, not when this update came: the runner
            // re-sends every window it has seen, and a re-sent one must not
            // replace a newer reading from the probe or another session.
            if Self.harness(of: slot.record) == .codex, let codexUsage, !limits.isEmpty {
                let received = now()
                for limit in limits.compactMap(Self.rateLimit) {
                    codexUsage.record([limit], at: limit.observedAtDate ?? received)
                }
            }
            if slot.usageLimit != nil,
               !limits.contains(where: { $0.objectValue?["status"]?.stringValue == "rejected" }) {
                slot.usageLimit = nil
                slot.usageLimitReportedAt = nil
            }
        case "session.ended":
            slot.sawEnded = true
            slot.stop = nil
            if slot.turnState == "running" { slot.turnState = "idle" }
            // What it ran ended with it.
            slot.liveTasks.removeAll()
            slot.schedules.processEnded()
        case "item.upserted":
            if let call = AgentArmedSchedules.Call(event: payload),
               AgentArmedSchedules.counts(call, forProcessSince: slot.record.createdAt) {
                slot.schedules.apply(call)
            }
        case "task.updated":
            if let id = payload["task_id"]?.stringValue {
                let live = payload["status"]?.stringValue == AgentTaskStatus.running.rawValue
                    && payload["ambient"]?.boolValue != true
                if live { slot.liveTasks.insert(id) } else { slot.liveTasks.remove(id) }
            }
        case "request.opened":
            if let id = payload["request_id"]?.stringValue { slot.openRequests.insert(id) }
        case "request.resolved":
            if let id = payload["request_id"]?.stringValue { slot.openRequests.remove(id) }
        case "notice":
            if payload["code"]?.stringValue == "claude_start_failed" {
                let text = payload["text"]?.stringValue ?? "Claude Code failed to start."
                noteFailureLater(slot.session, text)
            } else if payload["code"]?.stringValue == "usage_limit" {
                noteLimit(slot, resetsAt: payload["data"]?.objectValue?["resets_at"]?.stringValue,
                          message: payload["text"]?.stringValue, turnID: payload["turn_id"]?.stringValue)
            } else if payload["code"]?.stringValue == "interrupt_unresponsive" {
                // The runner gave up on the interrupt and the close: Force
                // stop is the way out. It counts even for a Stop crowd has
                // no record of: crowd restarted since, and the runner, which
                // escalates on its own, resends what crowd hadn't stored.
                if slot.stop != nil {
                    slot.stop?.unresponsiveAt = now()
                } else if slot.turnState == "running" {
                    slot.stop = AgentStopState(requestedAt: now(), unresponsiveAt: now())
                }
            } else if payload["code"]?.stringValue == "permission_mode",
                      let mode = payload["data"]?.objectValue?["permission_mode"]?.stringValue,
                      AgentRuntimePermissionMode.all.contains(mode) {
                // The mode Claude Code reports is the session's: the picker shows it.
                await sessions.setPermissionMode(slot.session, mode)
            }
        default: break
        }
        publish(slot)
    }

    /// A turn that ended at the usage limit records it; a turn that
    /// completed proves there is none (crow#1623).
    private func noteTurnLimit(_ slot: Slot, _ payload: [String: JSONValue]) {
        switch payload["status"]?.stringValue {
        case "completed":
            slot.usageLimit = nil
            slot.usageLimitReportedAt = nil
        case "failed":
            guard let failure = payload["failure"]?.objectValue,
                  failure["class"]?.stringValue == "usage_limit" else { return }
            noteLimit(slot, resetsAt: failure["reset_at"]?.stringValue,
                      message: failure["message"]?.stringValue, turnID: payload["turn_id"]?.stringValue)
        default:
            break
        }
    }

    /// Record the runner's usage limit. A repeated report keeps the first
    /// `detectedAt` and the later reset, and renews the limit from now
    /// (``AgentRunnerInfo/usageLimitInForce(at:)`` counts from the latest
    /// report), so a limit the runner still reports never lapses.
    private func noteLimit(_ slot: Slot, resetsAt: String?, message: String?, turnID: String?) {
        let reportedAt = now()
        let resets = resetsAt.flatMap(Self.date(iso:))
        var limit = slot.usageLimit
            ?? AgentUsageLimit(detectedAt: reportedAt, source: .runtime)
        if let resets, limit.resetsAt.map({ resets > $0 }) ?? true { limit.resetsAt = resets }
        if let message, !message.isEmpty { limit.message = message }
        if let turnID { limit.turnID = turnID }
        slot.usageLimit = limit
        slot.usageLimitReportedAt = reportedAt
    }

    /// An ISO 8601 time from the runner, with or without fractional seconds.
    static func date(iso: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    }

    private func noteConversation(_ slot: Slot, _ id: String) async {
        guard !id.isEmpty, slot.conversationID != id else { return }
        slot.conversationID = id
        await sessions.recordConversationID(slot.session, id, Self.harness(of: slot.record))
    }

    /// Let a runner finish what it is doing, then start a fresh one for the
    /// session: one from another crowd version, or one that outlived the
    /// session's agent change.
    private func replaceWhenIdle(_ slot: Slot) {
        slot.expectedExit = true
        slot.replaceAfterExit = true
        setState(slot, .replacing)
        try? slot.connection?.send(["type": .string("shutdown"), "reason": .string("replaced"), "when": .string("idle")])
    }

    private func connectionClosed(session: UUID, token: UUID, epoch: Int) async {
        guard let slot = slots[session], slot.token == token, slot.epoch == epoch else { return }
        slot.connection = nil
        resumeWelcomeWaiters(slot, epoch: epoch)
        publish(slot)
        guard !slot.exited, !detached, !slot.connecting, slot.state != .starting else { return }
        if slot.state == .stopping {
            // `stopRunner` waits for the exit; its shutdown command needs no answer.
            failPending(slot, "The SDK runtime is stopping.")
        }
        if !slot.spawned, !processAlive(slot) {
            await handleExit(slot, status: nil)
            return
        }
        if slot.state == .stopping { return }
        reconnect(slot)
    }

    /// Reconnect while the runner lives, backing off from 100 ms to 5 s.
    private func reconnect(_ slot: Slot) {
        guard slot.reconnecting == nil else { return }
        if slot.state == .running { setState(slot, .reconnecting) }
        let id = slot.session
        let token = slot.token
        let (low, high) = (timing.backoffMin, timing.backoffMax)
        var first = low
        for _ in 0..<min(slot.storeFailures, 16) { first = min(first * 2, high) }
        slot.reconnectGeneration += 1
        let generation = slot.reconnectGeneration
        slot.reconnecting = Task { [weak self, first] in
            var delay = first
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                guard let self, await self.reconnectOnce(id, token: token, generation: generation) else { break }
                delay = min(delay * 2, high)
            }
            await self?.reconnectEnded(id, token: token, generation: generation)
        }
    }

    /// One attempt. True to try again.
    private func reconnectOnce(_ id: UUID, token: UUID, generation: Int) async -> Bool {
        guard let slot = slots[id], slot.token == token, slot.reconnectGeneration == generation,
              !slot.exited, !detached else { return false }
        if slot.greeted { return false }
        if !slot.spawned, !processAlive(slot) {
            await handleExit(slot, status: nil)
            return false
        }
        guard let connection = try? host.connect(directory.socketPath(id)) else { return true }
        let epoch = attach(slot, connection)
        guard let welcome = await greet(slot, epoch: epoch, timeout: timing.welcome) else {
            connection.close()
            return true
        }
        guard welcome.runnerID == slot.record.runnerID else {
            log("agent runner for \(id.uuidString): the socket answers as another runner")
            connection.close()
            return false
        }
        // Closed again before this resumed (a store failed on the resend,
        // say): its close found this reconnect still running, so try again.
        guard slot.epoch == epoch, slot.connection != nil else { return true }
        if slot.state == .reconnecting { setState(slot, .running) }
        log("agent runner for \(id.uuidString) reconnected")
        // Done now, not after the next hop: a close from here on must start
        // a new reconnect.
        slot.reconnecting = nil
        return false
    }

    private func reconnectEnded(_ id: UUID, token: UUID, generation: Int) {
        guard let slot = slots[id], slot.token == token, slot.reconnectGeneration == generation else { return }
        slot.reconnecting = nil
    }

    // MARK: - Commands

    private func command(
        _ id: UUID, _ type: String, _ fields: [String: JSONValue], commandID: String
    ) async throws -> [String: JSONValue] {
        guard let slot = slots[id], !slot.exited, slot.state != .stopped else { throw AgentRuntimeError.notRunning }
        if type != "start", type != "shutdown", slot.state == .starting || slot.state == .stopping {
            throw AgentRuntimeError.notRunning
        }
        var frame = fields
        frame["type"] = .string(type)
        frame["command_id"] = .string(commandID)
        let token = slot.token
        let timeout = timing.limit(type, harness: Self.harness(of: slot.record))
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.commandTimedOut(id, token: token, commandID: commandID, after: timeout)
        }
        return try await withCheckedThrowingContinuation { continuation in
            if let pending = slot.pending[commandID] {
                pending.waiters.append(continuation)
                return
            }
            let pending = Pending(frame: frame)
            pending.waiters.append(continuation)
            slot.pending[commandID] = pending
            // Not connected: it goes out on the next welcome.
            if slot.greeted { try? slot.connection?.send(frame) }
        }
    }

    private func commandTimedOut(_ id: UUID, token: UUID, commandID: String, after timeout: Duration) {
        guard let slot = slots[id], slot.token == token, let pending = slot.pending.removeValue(forKey: commandID) else { return }
        for waiter in pending.waiters {
            waiter.resume(throwing: AgentRuntimeError.unavailable(
                "The SDK runtime didn't answer in \(timeout). Retrying with the same command id is safe."))
        }
    }

    private func failPending(_ slot: Slot, _ why: String) {
        let pending = slot.pending
        slot.pending = [:]
        for entry in pending.values {
            for waiter in entry.waiters { waiter.resume(throwing: AgentRuntimeError.unavailable(why)) }
        }
    }

    /// Apply a change to the live runner (now, or when its turn ends) and
    /// keep it on the session, so every later start uses it. With no runner
    /// it is only kept. The permission mode kept is the one Claude Code says
    /// is in effect.
    private func setOptionsNow(
        _ id: UUID, _ options: AgentRuntimeOptionsChange, commandID: String
    ) async throws -> AgentOptionsReceipt {
        var receipt = AgentOptionsReceipt(applied: .nextStart)
        if let slot = slots[id], [.running, .reconnecting].contains(slot.state) {
            var change: [String: JSONValue] = [:]
            if let mode = options.permissionMode {
                change["permission_mode"] = .string(mode)
                // The operator may have chosen it since this runner started
                // (crow#2039), or taken it back while this waited its turn.
                if mode == "auto", Self.harness(of: slot.record) == .opencode {
                    guard let session = await sessions.session(id), await sessions.runsWithoutAsking(session) else {
                        throw AgentRuntimeError.refused(
                            "This session can't run in auto. " + AgentRuntimePermissionMode.unknownMode(
                                AgentRuntimePermissionMode.modes(for: .openCode), asked: mode, agent: .openCode))
                    }
                    change["run_without_asking"] = .bool(true)
                }
            }
            // Null puts the model or effort back to Claude Code's default.
            if let model = options.model { change["model"] = model.isEmpty ? .null : .string(model) }
            if let effort = options.effort { change["effort"] = effort.isEmpty ? .null : .string(effort) }
            if let ultracode = options.ultracode { change["ultracode"] = .bool(ultracode) }
            let answer = try await command(id, "set_options", ["options": .object(change)], commandID: commandID)
            switch answer["applied"]?.stringValue {
            case "now": receipt.applied = .now
            case "after_turn": receipt.applied = .afterTurn
            default: receipt.applied = .nextStart
            }
            receipt.permissionMode = answer["permission_mode"]?.stringValue
        }
        if options.model != nil || options.effort != nil {
            await sessions.setModelAndEffort(id, options.model, options.effort)
            noteOptions(id, options)
        }
        if let mode = receipt.permissionMode ?? options.permissionMode, AgentRuntimePermissionMode.all.contains(mode) {
            await sessions.setPermissionMode(id, mode)
            receipt.permissionMode = mode
        }
        return receipt
    }

    /// A model or effort change, on the lists kept for this session: their
    /// model and effort are what it runs with, which `get-agent-options`
    /// shows for a session that chose none. Back to the default, the model
    /// is the list's `default` row, or unknown.
    private func noteOptions(_ id: UUID, _ options: AgentRuntimeOptionsChange) {
        func apply(_ catalog: inout AgentRuntimeCatalog) {
            if let model = options.model {
                let fallback = catalog.model(AgentComposerOptions.defaultChoice)?.value
                catalog.model = model.isEmpty ? fallback : model
                // The old model's default, if none was chosen.
                catalog.effort = nil
            }
            if let effort = options.effort { catalog.effort = effort.isEmpty ? nil : effort }
        }
        if let slot = slots[id] {
            slot.optionChanges += 1
            if var catalog = slot.catalog {
                apply(&catalog)
                slot.catalog = catalog
            }
        }
        board.updateCatalog(id, apply)
    }

    /// The models this runner's Claude Code offers, read once per runner.
    private func catalogNow(_ id: UUID) async throws -> AgentRuntimeCatalog {
        guard let slot = slots[id], [.running, .reconnecting].contains(slot.state) else {
            throw AgentRuntimeError.notRunning
        }
        if let catalog = slot.catalog { return catalog }
        return try await readCatalog(id)
    }

    private func readCatalog(_ id: UUID) async throws -> AgentRuntimeCatalog {
        guard let slot = slots[id], [.running, .reconnecting].contains(slot.state) else {
            throw AgentRuntimeError.notRunning
        }
        let changes = slot.optionChanges
        let answer = try await command(id, "options", [:], commandID: "options-\(UUID().uuidString.lowercased())")
        let catalog = AgentRuntimeCatalog(
            models: (answer["models"]?.arrayValue ?? []).compactMap(AgentModelInfo.init(json:)),
            model: answer["model"]?.stringValue, effort: answer["effort"]?.stringValue,
            permissionMode: answer["permission_mode"]?.stringValue,
            reportsDefaults: answer["defaults"]?.boolValue ?? false, ultracode: answer["ultracode"]?.boolValue)
        let agent = await sessions.session(id)?.agentKind ?? .claudeCode
        // An option changed, or the runner did, while this was read: what is
        // kept is newer (`noteOptions`).
        guard slots[id] === slot, slot.optionChanges == changes else { return slot.catalog ?? catalog }
        slot.catalog = catalog
        board.setCatalog(id, catalog, agent: agent)
        return catalog
    }

    /// A Stop (or Force stop) went to the runner: track it until its turn ends.
    private func noteStop(_ id: UUID, force: Bool) {
        guard let slot = slots[id] else { return }
        if force {
            var stop = slot.stop ?? AgentStopState(requestedAt: now())
            stop.forceRequestedAt = now()
            slot.stop = stop
        } else if slot.stop == nil, slot.turnState == "running" {
            slot.stop = AgentStopState(requestedAt: now())
        }
        publish(slot)
    }

    // MARK: - Stop

    private func stopNow(_ id: UUID, reason: String) async {
        if let slot = slots[id] {
            await stopRunner(slot, reason: reason)
            return
        }
        // A record no slot tracks.
        guard let record = directory.readRecord(id) else { return }
        guard let slot = await adopt(id, record: record) else { return }
        await stopRunner(slot, reason: reason)
    }

    /// Ask the runner to stop; it closes its query, gives `claude` 5 s, sends
    /// its last events and removes its files once crowd acks them. After 8 s
    /// crowd signals its group: SIGTERM, then SIGKILL.
    private func stopRunner(_ slot: Slot, reason: String) async {
        if slot.exited {
            await handleExit(slot, status: nil)
            return
        }
        slot.expectedExit = true
        slot.replaceAfterExit = false
        setState(slot, .stopping)
        if slot.greeted, let connection = slot.connection {
            // Not awaited: the stop budget runs from here whether or not a
            // wedged runner ever answers.
            try? connection.send([
                "type": .string("shutdown"), "reason": .string(reason), "when": .string("now"),
                "command_id": .string("shutdown-\(UUID().uuidString.lowercased())"),
            ])
        } else if let pid = slot.record.pid {
            // Its SIGTERM handler runs the same shutdown.
            host.signalGroup(pid, SIGTERM)
        }
        if !(await waitExit(slot, timing.stopWait)) {
            log("agent runner for \(slot.session.uuidString) didn't stop in \(timing.stopWait); killing it")
            await terminate(slot)
        }
        await handleExit(slot, status: nil)
    }

    /// SIGTERM to the group, SIGKILL after the grace period. Then the
    /// runner's `claude`, which runs in a group of its own.
    private func terminate(_ slot: Slot) async {
        guard let pid = slot.record.pid, !slot.exited else { return }
        // Noted while they are still the runner's children, with their start
        // times so a reused pid is never signalled.
        let claudes = host.childGroupLeaders(of: pid).compactMap { child in host.startTime(child).map { (child, $0) } }
        host.signalGroup(pid, SIGTERM)
        if !(await waitExit(slot, timing.killGrace)) {
            host.signalGroup(pid, SIGKILL)
            _ = await waitExit(slot, timing.killGrace)
            if !slot.spawned { slot.exited = true }
        }
        await endClaudes(claudes)
    }

    /// A killed runner's watcher sends its `claude` SIGTERM, then SIGKILL
    /// 5 s later. Wait for that here, and SIGKILL the group after the grace
    /// period, so when `stop` returns no process holds the transcript.
    private func endClaudes(_ claudes: [(pid: Int32, started: UInt64)]) async {
        func alive(_ c: (pid: Int32, started: UInt64)) -> Bool {
            host.isAlive(c.pid) && host.startTime(c.pid) == c.started
        }
        let deadline = ContinuousClock.now + timing.killGrace
        while claudes.contains(where: alive), ContinuousClock.now < deadline {
            try? await Task.sleep(for: timing.poll)
        }
        let left = claudes.filter(alive)
        for claude in left {
            log("agent runner's claude (pid \(claude.pid)) outlived it; killing its group")
            host.signalGroup(claude.pid, SIGKILL)
        }
        let killed = ContinuousClock.now + timing.killGrace
        while left.contains(where: alive), ContinuousClock.now < killed {
            try? await Task.sleep(for: timing.poll)
        }
    }

    private func processAlive(_ slot: Slot) -> Bool {
        guard let pid = slot.record.pid else { return false }
        guard host.isAlive(pid) else { return false }
        if let expected = slot.record.processStartTime, let started = host.startTime(pid), started != expected { return false }
        return true
    }

    private func waitExit(_ slot: Slot, _ timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while true {
            if slot.exited { return true }
            if !slot.spawned, !processAlive(slot) {
                slot.exited = true
                return true
            }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: timing.poll)
        }
    }

    // MARK: - Exit

    private func childExited(_ id: UUID, token: UUID, status: Int32) async {
        guard let slot = slots[id], slot.token == token else { return }
        await handleExit(slot, status: status)
    }

    /// The runner is gone: store what it journaled and never sent, write its
    /// `session.ended` if it couldn't, and clear its files. An unexpected exit
    /// counts toward the crash-loop fallback.
    private func handleExit(_ slot: Slot, status: Int32?) async {
        guard !slot.exitHandled else { return }
        slot.exitHandled = true
        slot.exited = true
        let id = slot.session
        if slot.warmedAt != nil {
            // Nobody waited for it: no crash, no recovery. The session is
            // still recorded as parked, and its next input starts another.
            log("agent runner for \(id.uuidString): gone before the operator sent what they were typing")
            slot.expectedExit = true
            warmedForNothing.insert(id)
        }
        slot.reconnecting?.cancel()
        slot.reconnecting = nil
        slot.connection?.close()
        slot.connection = nil
        failPending(slot, "The SDK runtime exited.")
        resumeWelcomeWaiters(slot, epoch: nil)

        // A hand-over the last connection started finishes first. The drain
        // starts after what the sink was handed, and commits it too.
        while slot.reserved > slot.stored {
            await withCheckedContinuation { slot.storeWaiters.append($0) }
        }
        let after = max(slot.stored, await sink.lastStoredSeq(session: id, runnerID: slot.record.runnerID))
        let drained = await drainJournal(id, runnerID: slot.record.runnerID, after: after, slot: slot)
        let exitCode = status.flatMap(Self.exitCode)
        if !slot.sawEnded {
            let reason: AgentSessionEndReason = slot.expectedExit ? .stopped : .crashed
            await storeCrowdEvent(id, .sessionEnded(AgentRuntimeSessionEnded(reason: reason, exitCode: exitCode)))
        }
        if (directory.readRecord(id)?.runnerID ?? slot.record.runnerID) == slot.record.runnerID {
            directory.removeRunnerFiles(id, keepJournal: !drained)
        }
        if slots[id] === slot {
            slots[id] = nil
            publish(id, nil)
        }
        directory.pruneBundles(keeping: [])
        let described = status.map(Self.describe) ?? "exited"
        if !slot.expectedExit, !detached {
            log("agent runner for \(id.uuidString) \(described) unexpectedly")
            let why = "The SDK runtime \(described) unexpectedly."
            // Restart recovery (crow#1625) runs once the crash-loop accounting
            // is done: a session the limit just stopped is on the terminal, or
            // marked crash-stopped (crow#2037), and is never started again,
            // nor that exit continued.
            Task {
                await self.noteFailure(id, why)
                await self.unexpectedExitHandler?(id)
            }
        } else {
            log("agent runner for \(id.uuidString) stopped")
        }
        if slot.replaceAfterExit, !detached {
            let anotherAgent = slot.replacesAnotherAgent
            Task {
                do {
                    _ = try await self.start(session: id)
                } catch AgentRuntimeError.refused(let why) where anotherAgent {
                    await self.fallBackAfterAgentChange(id, why: why)
                } catch {
                    self.log("agent runner for \(id.uuidString): no replacement: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Whether draining a dead runner's journal also writes crowd's
    /// `session.ended` (`crashed`) for it, when the journal holds none of the
    /// runner's own. That event ends what the runner ran: its live tasks and
    /// the calls that launched them (crow#1695).
    private enum JournalEnd {
        /// The caller writes it (`handleExit`).
        case never
        /// The runner is gone and nothing saw it go (`adopt`, its pid gone).
        case always
        /// A journal an earlier drain couldn't store (no record names it):
        /// whatever `session.ended` crowd wrote then went in before these
        /// events, so one follows them. Nothing when it holds no events.
        case afterEvents
    }

    /// Store a dead runner's unacked events (`runnerID` nil: a journal with
    /// no record, whose event ids name their runner), and commit them with
    /// everything the sink holds for the session; then its `session.ended`,
    /// as `end` says. False when that commit failed: the journal must then be
    /// kept, and nothing ends until a later drain stores it.
    @discardableResult
    private func drainJournal(
        _ id: UUID, runnerID: String?, after: Int, slot: Slot? = nil, end: JournalEnd = .never
    ) async -> Bool {
        let journal = directory.readJournal(id)
        var count = 0
        for entry in journal.entries where entry.runnerSeq > after {
            let runner = runnerID ?? String(entry.eventID.split(separator: ":").first ?? "")
            if runnerID == nil, entry.runnerSeq <= (await sink.lastStoredSeq(session: id, runnerID: runner)) { continue }
            await sink.submit(AgentRuntimeStoredEvent(
                sessionID: id, eventID: entry.eventID, runnerID: runner, runnerSeq: entry.runnerSeq, event: entry.event))
            if let slot {
                slot.reserved = max(slot.reserved, entry.runnerSeq)
                slot.stored = max(slot.stored, entry.runnerSeq)
                await observe(slot, entry.event)
            }
            count += 1
        }
        do {
            try await sink.flush(session: id)
        } catch {
            log("WARNING: agent runner for \(id.uuidString): its journal wasn't stored "
                + "(\(error.localizedDescription)); keeping it for the next try")
            return false
        }
        if count > 0 { log("agent runner for \(id.uuidString): stored \(count) event(s) from its journal") }
        // A runner that stops writes `session.ended` last, so a journal
        // holding unacked events holds it too, if the runner wrote one.
        let endedItself = journal.entries.contains { $0.event.objectValue?["type"]?.stringValue == "session.ended" }
        let writeEnd = switch end {
        case .never: false
        case .always: !endedItself
        case .afterEvents: !endedItself && !journal.entries.isEmpty
        }
        if writeEnd {
            await storeCrowdEvent(id, .sessionEnded(AgentRuntimeSessionEnded(reason: .crashed)))
        }
        return true
    }

    private func storeCrowdEvent(_ id: UUID, _ body: AgentRuntimeEventBody) async {
        let event = AgentRuntimeEvent(sessionID: id, at: Self.timestamp(now()), body: body)
        guard let data = try? JSONEncoder().encode(event),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }
        do {
            try await sink.store(AgentRuntimeStoredEvent(
                sessionID: id, eventID: "crowd:\(UUID().uuidString.lowercased())",
                runnerID: AgentRuntimeStoredEvent.crowdRunnerID, runnerSeq: 0, event: json))
        } catch {
            log("WARNING: session \(id.uuidString): crowd's \(body.type.rawValue) event wasn't stored: \(error.localizedDescription)")
        }
    }

    // MARK: - Crash loop

    private func noteFailureLater(_ id: UUID, _ why: String) {
        Task { await self.noteFailure(id, why) }
    }

    /// Three unexpected runner exits or Claude Code start failures in ten
    /// minutes: back to the terminal runtime, stopped, and the operator told.
    func noteFailure(_ id: UUID, _ why: String) async {
        let cutoff = now().addingTimeInterval(-timing.crashWindow)
        var list = (failures[id] ?? []).filter { $0 > cutoff }
        list.append(now())
        failures[id] = list
        guard list.count >= timing.crashLimit else { return }
        failures[id] = nil
        await fallBack(id, why: why)
    }

    /// The runner that outlived the session's agent change is gone, and the
    /// SDK runtime refused the new agent's (one it doesn't run, or a Codex
    /// this host can't start): the session goes to the terminal runtime, as a
    /// Manager launch whose SDK start is refused does (crow#1875). The agent
    /// change cleared its conversation, so the terminal starts a new one.
    private func fallBackAfterAgentChange(_ id: UUID, why: String) async {
        let name = await sessions.session(id)?.name ?? id.uuidString
        log("agent runner for \(id.uuidString) (\(name)): the SDK runtime refused its new agent (\(why)); "
            + "falling back to the terminal runtime")
        let lead = "This session's agent changed, and the SDK runtime didn't start the new one (\(why))"
        let text: String
        if let stayed = await sessions.fallBackToTerminal(id) {
            text = "\(lead). \(stayed)"
        } else {
            text = "\(lead), so Crow moved it to the terminal runtime."
        }
        await storeCrowdEvent(id, .notice(AgentRuntimeNotice(level: .error, code: "runtime_fallback", text: text)))
        await sessions.notifyFallback(id, text)
    }

    private func fallBack(_ id: UUID, why: String) async {
        let name = await sessions.session(id)?.name ?? id.uuidString
        let failed = "The SDK runtime failed \(timing.crashLimit) times in \(Int(timing.crashWindow / 60)) minutes"
        log("agent runner for \(id.uuidString) (\(name)): falling back to the terminal runtime. \(why)")
        // Before anything waits, so none of Crow's messages starts it meanwhile.
        await sessions.setCrashStopped(id, now())
        // The runner stops first, so the terminal that resumes the
        // conversation never runs beside it (crow#1624).
        if slots[id] != nil { try? await stop(session: id, reason: "stopped") }
        let text: String
        if let instead = await sessions.fallBackToTerminal(id) {
            log("agent runner for \(id.uuidString) (\(name)): not resumed in a terminal. \(instead)")
            // Stopped, not parked: a parked session (crow#1818) couldn't
            // start this often.
            if await sessions.session(id)?.agentParkedAt != nil { await sessions.setParked(id, nil) }
            text = "\(failed). \(instead) Last failure: \(why)"
        } else {
            text = "\(failed), so Crow moved this session back to the terminal runtime, where it resumes the same "
                + "conversation. Last failure: \(why)"
        }
        // On a terminal there is nothing to hold. Where it stayed, a message
        // may have started it meanwhile, which cleared the mark: marked again
        // only if the stop above ended that runner too.
        if await sessions.session(id)?.agentRuntime != .sdk {
            await sessions.setCrashStopped(id, nil)
        } else if slots[id].map({ $0.state == .stopping }) ?? true {
            await sessions.setCrashStopped(id, now())
        }
        await storeCrowdEvent(id, .notice(AgentRuntimeNotice(level: .error, code: "runtime_fallback", text: text)))
        await sessions.notifyFallback(id, text)
    }

    // MARK: - State

    private func setState(_ slot: Slot, _ state: AgentRunnerState) {
        slot.state = state
        publish(slot)
    }

    private func publish(_ slot: Slot) {
        guard slots[slot.session] === slot else { return }
        publish(slot.session, info(slot))
    }

    private func publish(_ id: UUID, _ info: AgentRunnerInfo?) {
        let before = board.get(id)
        board.set(id, info)
        // Most events (streamed text, tool output) change nothing visible.
        guard before != info else { return }
        let changed = sessions.statusChanged
        Task { await changed(id) }
    }

    private func info(_ slot: Slot) -> AgentRunnerInfo {
        var versions = slot.welcome?.versions ?? [:]
        if versions.isEmpty {
            versions["bundle"] = slot.record.bundleVersion
            versions["sdk"] = slot.record.sdkVersion
            if let node = slot.record.nodeVersion { versions["node"] = node }
            if let claude = slot.record.claudeVersion { versions["claude"] = claude }
            if let codex = slot.record.codexVersion { versions["codex"] = codex }
            if let opencode = slot.record.opencodeVersion { versions["opencode"] = opencode }
            if let grok = slot.record.grokVersion { versions["grok"] = grok }
            if let antigravity = slot.record.antigravityVersion { versions["antigravity"] = antigravity }
        }
        return AgentRunnerInfo(
            state: slot.state, pid: slot.record.pid, runnerID: slot.record.runnerID, connected: slot.greeted,
            protocolVersion: slot.welcome?.protocolVersion ?? slot.record.protocolVersion, versions: versions,
            turnState: slot.turnState, pendingRequests: slot.openRequests.sorted(),
            liveTasks: slot.liveTasks.sorted(), usageLimit: slot.usageLimit,
            usageLimitReportedAt: slot.usageLimitReportedAt, stop: slot.stop, context: slot.context, model: slot.model,
            warmed: slot.warmedAt != nil)
    }

    // MARK: - Helpers

    static func exitCode(_ status: Int32) -> Int? {
        (status & 0x7f) == 0 ? Int((status >> 8) & 0xff) : nil
    }

    static func describe(_ status: Int32) -> String {
        if let code = exitCode(status) { return "exited with status \(code)" }
        return "was killed by signal \(status & 0x7f)"
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}

/// What the one-agent gate found in a session's managed tmux panes.
enum TerminalAgent: Sendable, Equatable {
    /// No managed terminal, or only shells in them.
    case none
    /// An agent runs in one.
    case live
    /// The session has managed terminals, but tmux couldn't be read.
    case unknown
}
