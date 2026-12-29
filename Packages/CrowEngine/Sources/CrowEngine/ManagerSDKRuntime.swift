import CrowCore
import CrowPersistence
import CrowTerminal
import Foundation

// Managers on the SDK runtime (crow#1634, part of the SDK runtime epic #1612).
//
// A Manager runs on the SDK when the global flag is on, its `agentRuntime` is
// `sdk` (a new one takes `sdkRuntime.byKind.manager`) and its agent is Claude
// Code, or Codex (crow#1875) or OpenCode (crow#2039) on a host that can start
// it. It then has no tmux
// terminal: its agent runs in a detached runner, started at crowd start and on
// demand, resumed by its conversation id. Its first message is its brief, and
// `seeded` means the runner acknowledged it.
// Every Crow-generated input reaches it as a queued turn through
// `AgentInputRouter`, never as keystrokes. Nothing starts a runner before
// crowd has reattached the ones a previous crowd left. If a runner still can't
// start after a few tries, and none of this Manager's runners may be running,
// the Manager goes back to a terminal resuming the same conversation, so it is
// never left unusable. An OpenCode Manager with a conversation stays instead,
// stopped: no terminal can resume it, and the next message tries again.

/// What crowd's SDK event store (#1619) gives a Manager: the receipts its
/// brief is recorded under, and its recent conversation for a handoff brief.
/// And a review: whether its brief reached the agent (crow#2039).
public protocol AgentRuntimeRecords: Sendable {
    /// Whether a command with this id was accepted.
    func isAccepted(commandID: String) async -> Bool
    /// Record that the runner took a command Crow sent outside the RPCs.
    func recordAccepted(commandID: String, type: String, sessionID: UUID) async throws
    /// The newest messages of the session's conversation, oldest first, as
    /// plain lines. Nil when nothing is stored.
    func recentConversation(session: UUID, itemLimit: Int) async -> String?
    /// Whether the session has the turn that the message sent under
    /// `messageID` opened: it reached the agent.
    func hasTurn(session: UUID, messageID: UUID) async throws -> Bool
}

extension AgentEventStore: AgentRuntimeRecords {
    public func isAccepted(commandID: String) async -> Bool {
        ((try? receipt(commandID: commandID)) ?? nil)?.status == .accepted
    }

    public func recordAccepted(commandID: String, type: String, sessionID: UUID) async throws {
        try append(session: sessionID, events: [], command: AgentCommand(id: commandID, type: type, sessionID: sessionID))
    }

    public func hasTurn(session: UUID, messageID: UUID) async throws -> Bool {
        let recent = try recoveryView(session: session, turnLimit: SDKJobRunner.turnWindow).recentTurns
        let turns = Dictionary(recent.map { ($0.turnID, $0) }, uniquingKeysWith: { first, _ in first })
        let expected = AgentRuntimeID.turn(userMessageUUID: messageID.uuidString.lowercased())
        return SDKJobRunner.turn(expected, in: turns) != nil
    }

    public func recentConversation(session: UUID, itemLimit: Int) async -> String? {
        guard let snapshot = try? snapshot(session: session, itemLimit: itemLimit) else { return nil }
        return ManagerSDKConversation.lines(snapshot.items.filter { $0.threadID == "main" }.map(\.item))
    }
}

/// The recent conversation of an SDK Manager, as a handoff brief carries it
/// in place of a terminal's scrollback.
enum ManagerSDKConversation {
    static func lines(_ items: [AgentRuntimeItem]) -> String? {
        var out: [String] = []
        for item in items {
            switch item.kind {
            case .userMessage:
                if let text = item.text, !text.isEmpty { out.append("Operator: \(text)") }
            case .assistantMessage:
                if let text = item.text, !text.isEmpty { out.append("Agent: \(text)") }
            case .toolCall:
                if let name = item.toolName { out.append("Tool: \(name)") }
            default:
                continue
            }
        }
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }
}

/// How long an SDK Manager's launch and deliveries wait. Tests shorten them.
struct ManagerSDKTiming {
    /// How long a delivery waits for a starting runner to attach.
    var attachWait: TimeInterval = 20
    var poll: Duration = .milliseconds(200)
    /// How long `create-manager` waits for the runner to take the brief
    /// before it answers. The launch goes on after.
    var launchWait: TimeInterval = 40
    /// An auto-dispatch held for a Manager that can't take it yet tries
    /// again after this long, until it is delivered or the Manager is gone.
    var holdRetry: Duration = .seconds(5)
    /// A refused start is tried this many times in all, `startRetry` apart,
    /// before the launch settles on what the refusal means: a runner still
    /// stopping, or panes Crow couldn't read, clear in a moment.
    var startAttempts = 3
    var startRetry: Duration = .seconds(2)
    var now: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
}

/// What an SDK Manager's launch came to.
public enum ManagerSDKLaunchOutcome: Sendable, Equatable {
    /// The runner runs. `seeded`: it acknowledged the brief; nil when there
    /// was none.
    case running(seeded: Bool?)
    /// The runner didn't start, so the Manager went back to a terminal
    /// (seeded there with its brief, as argv).
    case movedToTerminal(String)
    /// The runner didn't start, and the Manager has no terminal either.
    case failed(String)

    /// `create-manager`'s warning when an SDK Manager's runner didn't take
    /// its prompt. `outcome` nil: the launch was still going when the RPC
    /// stopped waiting. It points at the SDK session view, not a terminal.
    public static func unseededWarning(_ outcome: ManagerSDKLaunchOutcome?, sessionID: UUID) -> String {
        let why: String
        switch outcome {
        case nil: why = "its SDK runner hadn't acknowledged it yet"
        case .running: why = "its SDK runner didn't acknowledge it"
        case .movedToTerminal(let reason), .failed(let reason): why = reason
        }
        return "The Manager started without its prompt (\(why)). Open it in the session view to see whether it "
            + "arrived; if not, send it there or with `crow send --session \(sessionID.uuidString) \"<prompt>\"`."
    }
}

extension ManagerSessionController {
    /// The command id a Manager's brief is sent and recorded under. One per
    /// Manager: a relaunch never sends its brief twice.
    nonisolated static func seedCommandID(_ sessionID: UUID) -> String {
        "seed:\(sessionID.uuidString.lowercased())"
    }

    /// The runtime a new Manager gets: `sdkRuntime.byKind.manager` while the
    /// flag is on, for an agent the SDK runs Managers on (Claude Code, and
    /// Codex since crow#1875 and OpenCode since crow#2039 on a host whose
    /// check says it starts there, `host`, else
    /// ``SessionService/sdkHostStatus``), a terminal otherwise.
    /// Only where crowd runs the SDK runtime: without a supervisor nothing
    /// could start the runner. An explicit `requested` was checked by its RPC.
    /// A default the host check holds back is logged, with the check's reason.
    func newManagerRuntime(
        agentKind: AgentKind, requested: AgentRuntime? = nil, host: AgentRuntimeStatus? = nil
    ) -> AgentRuntime {
        guard owner.agentRuntime != nil, SDKRuntimeSettings.supports(agent: agentKind, kind: .manager) else {
            return .terminal
        }
        if let requested { return requested }
        let settings = sdkSettings()
        let host = host ?? owner.sdkHostStatus()
        if let why = settings.heldBackDefaultReason(kind: .manager, agent: agentKind, host: host) {
            CrowLog.info("[Manager] WARNING: a new \(agentKind.rawValue) Manager: \(why)")
        }
        return (try? settings.newSessionRuntime(
            requested: nil, kind: .manager, agent: agentKind, host: host)) ?? .terminal
    }

    /// The host check a new Manager on `agentKind` with no `--runtime`
    /// reads (``SessionService/sdkHost(forDefault:agent:)``): it waits for
    /// crowd's first check only where the Manager default wants the SDK for
    /// an agent the check holds back (crow#1875 review round 3).
    func sdkHostForNewManager(agentKind: AgentKind) async -> AgentRuntimeStatus? {
        guard owner.agentRuntime != nil, SDKRuntimeSettings.supports(agent: agentKind, kind: .manager) else {
            return nil
        }
        return await owner.sdkHost(forDefault: sdkSettings().runtime(for: .manager), agent: agentKind)
    }

    /// The same, for the primary Manager `ensureManagerSession` would create:
    /// nil at once when the primary already exists, so a crowd restart never
    /// waits on the check.
    func sdkHostForNewPrimaryManager() async -> AgentRuntimeStatus? {
        guard !appState.sessions.contains(where: { $0.id == AppState.managerSessionID }) else { return nil }
        return await sdkHostForNewManager(agentKind: appState.agentKind(for: .manager))
    }

    func usesSDK(_ sessionID: UUID) -> Bool {
        appState.sessions.first { $0.id == sessionID }.map { $0.isManager && $0.agentRuntime == .sdk } ?? false
    }

    // MARK: - Launch

    /// Start every SDK Manager's runner that isn't launching already: at
    /// crowd start, once the supervisor has reattached the runners a previous
    /// crowd left (``markSDKRuntimeReady()``), so a runner still running is
    /// kept and its conversation goes on. Before that it starts nothing:
    /// marking the runtime ready starts them. While the flag is off it starts
    /// nothing either: the flag-off reconciler moves each SDK Manager to a
    /// terminal at its next idle moment. A Manager whose idle runner crowd
    /// parked (crow#1818) stays parked: its next input starts it. One the crash
    /// limit stopped (crow#2039) waits for the operator's message, and the
    /// primary shows as exited meanwhile.
    func startSDKManagers() {
        guard sdkRuntimeReady, owner.agentRuntime != nil, sdkSettings().enabled else { return }
        for session in appState.managerSessions where session.agentRuntime == .sdk {
            guard session.status != .completed, session.status != .archived, !session.isAgentParked,
                  sdkLaunches[session.id] == nil else { continue }
            if session.isAgentCrashStopped {
                sdkRunnerStatusChanged(session.id)
                continue
            }
            launchSDKManager(session.id, brief: nil)
        }
    }

    /// crowd's supervisor has reattached the runners a previous crowd left,
    /// and recovery has run: SDK Managers may start. Starts the ones waiting.
    func markSDKRuntimeReady() {
        guard !sdkRuntimeReady else { return }
        sdkRuntimeReady = true
        let waiters = sdkReadyWaiters
        sdkReadyWaiters = []
        for waiter in waiters { waiter.resume() }
        startSDKManagers()
    }

    /// Wait for ``markSDKRuntimeReady()``.
    func awaitSDKRuntimeReady() async {
        guard !sdkRuntimeReady else { return }
        await withCheckedContinuation { sdkReadyWaiters.append($0) }
    }

    /// Wait up to `wait` for ``markSDKRuntimeReady()``; whether it came.
    func awaitSDKRuntimeReady(within wait: TimeInterval) async -> Bool {
        let deadline = sdkTiming.now().addingTimeInterval(wait)
        while !sdkRuntimeReady, sdkTiming.now() < deadline { await sdkTiming.sleep(sdkTiming.poll) }
        return sdkRuntimeReady
    }

    /// Start an SDK Manager's runner, then send its brief as its first
    /// message. Returns the launch, which `create-manager` may wait on.
    @discardableResult
    func launchSDKManager(_ id: UUID, brief: String?) -> Task<ManagerSDKLaunchOutcome, Never> {
        if let running = sdkLaunches[id] { return running }
        sdkLaunching.insert(id)
        if id == AppState.managerSessionID { appState.managerProcessExited = false }
        let task = Task { @MainActor [weak self] () -> ManagerSDKLaunchOutcome in
            guard let self else { return .failed("Crow is shutting down.") }
            let outcome = await self.runSDKLaunch(id, brief: brief)
            self.sdkLaunches[id] = nil
            self.sdkLaunching.remove(id)
            self.sdkRunnerStatusChanged(id)
            return outcome
        }
        sdkLaunches[id] = task
        return task
    }

    private func runSDKLaunch(_ id: UUID, brief: String?) async -> ManagerSDKLaunchOutcome {
        guard let runtime = owner.agentRuntime else {
            return moveToTerminal(id, why: "This Crow process doesn't run the SDK runtime.", brief: brief)
        }
        // A runner a previous crowd left is reattached first, so this start
        // finds it instead of putting a second agent on its conversation.
        await awaitSDKRuntimeReady()
        var attempt = 1
        while true {
            do {
                _ = try await runtime.start(session: id)
                break
            } catch AgentRuntimeError.refused(let why) {
                switch refusedStart(id, attempt: attempt, runtime: runtime) {
                case .giveUp:
                    CrowLog.info("[Manager] SDK runner for \(id.uuidString) not started: \(why)")
                    return .failed(why)
                case .retry:
                    attempt += 1
                    await sdkTiming.sleep(sdkTiming.startRetry)
                case .report:
                    return reportRefusedStart(id, why: why)
                case .stayStopped:
                    return reportRefusedStart(id, why: why, stopped: true)
                case .moveToTerminal:
                    return moveToTerminal(id, why: why, brief: brief)
                }
            } catch {
                CrowLog.info("[Manager] SDK runner for \(id.uuidString) didn't start: \(error.localizedDescription)")
                return .failed("The SDK runtime didn't start: \(error.localizedDescription)")
            }
        }
        guard let brief, !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .running(seeded: nil)
        }
        return .running(seeded: await seedSDKManager(id, brief: brief, runtime: runtime))
    }

    /// What a refused start of an SDK Manager's runner leads to.
    enum RefusedStart: Equatable {
        /// Nothing more to do here (see ``refusedStart(_:attempt:runtime:)``).
        case giveUp
        /// Try again after `startRetry`.
        case retry
        /// Tell the operator, and leave the Manager on the SDK runtime.
        case report
        /// The same, for one whose runner has stopped: an OpenCode Manager,
        /// whose conversation no terminal can resume (crow#2039).
        case stayStopped
        /// Move the Manager to a terminal resuming its conversation.
        case moveToTerminal
    }

    /// A refusal changes the Manager's runtime only once it has outlasted a
    /// few tries and nothing of this Manager's may still be running:
    /// - no longer an SDK Manager to start (switched, completed, archived,
    ///   gone): give up;
    /// - the flag is off: give up, and leave it to the flag-off reconciler,
    ///   which moves it to a terminal at its next idle moment;
    /// - otherwise try again, `startAttempts` times in all, since some
    ///   refusals clear in a moment (a runner still stopping, panes Crow
    ///   couldn't read);
    /// - then, while one of its runners may still be running (stopping, say),
    ///   report it and leave the Manager where it is: a terminal on the same
    ///   conversation would be a second agent;
    /// - or while it is an OpenCode Manager with a conversation, which no
    ///   terminal can resume and nothing would bring back (crow#2039);
    /// - else move it to a terminal, so it stays usable.
    func refusedStart(_ id: UUID, attempt: Int, runtime: any AgentRuntimeControl) -> RefusedStart {
        guard let session = appState.sessions.first(where: { $0.id == id }), session.isManager,
              session.agentRuntime == .sdk, session.status != .completed, session.status != .archived,
              sdkSettings().enabled
        else { return .giveUp }
        if attempt < sdkTiming.startAttempts { return .retry }
        guard runtime.runnerInfo(session: id).state == .stopped else { return .report }
        return session.agentKind != .openCode || RuntimeSwitchController.opencodeManagerMayLeave(session)
            ? .moveToTerminal : .stayStopped
    }

    private func reportRefusedStart(_ id: UUID, why: String, stopped: Bool = false) -> ManagerSDKLaunchOutcome {
        let agent = appState.sessions.first(where: { $0.id == id })?.agentKind ?? .claudeCode
        let text = stopped
            ? "The SDK runtime didn't start this Manager (\(why)). A terminal OpenCode can't resume its conversation, "
                + "which is in Crow's own OpenCode database, so it stays on the SDK runtime, stopped. Send it a message "
                + "to try again."
            : Self.refusedStartText(id, why: why, agent: agent)
        CrowLog.info("[Manager] \(text)")
        if let session = appState.sessions.first(where: { $0.id == id }) {
            owner.onRuntimeSwitchProblem?(session, text)
        }
        return .failed(text)
    }

    /// What a refused start says. Only an agent `crow set-runtime` can move
    /// is offered the move (crow#1875 review): Claude Code and Codex
    /// (crow#1874).
    nonisolated static func refusedStartText(_ id: UUID, why: String, agent: AgentKind) -> String {
        let lead = "The SDK runtime didn't start this Manager (\(why)), and its previous runner may still be "
            + "running, so it stays on the SDK runtime. Send it a message to try again"
        guard RuntimeSwitchController.switchableAgents.contains(agent) else { return lead + "." }
        return lead + ", or move it to a terminal with crow set-runtime --session \(id.uuidString) terminal."
    }

    /// Send the brief once, as the Manager's first message, and record that
    /// the runner took it (receipt `seed:<session>`).
    private func seedSDKManager(_ id: UUID, brief: String, runtime: any AgentRuntimeControl) async -> Bool {
        let commandID = Self.seedCommandID(id)
        if await owner.agentRecords?.isAccepted(commandID: commandID) == true { return true }
        guard await waitForRunner(id, runtime: runtime) else {
            CrowLog.info("[Manager] SDK runner for \(id.uuidString) didn't attach; its brief wasn't sent")
            return false
        }
        do {
            // A derived id: a retry of the same seed is applied once.
            try await runtime.send(
                session: id, content: [.text(brief)], attachments: [],
                commandID: AgentRuntimeRecoveryPolicy.messageUUID(for: commandID), mode: .queue)
        } catch {
            CrowLog.info("[Manager] SDK runner for \(id.uuidString) didn't take its brief: \(error.localizedDescription)")
            return false
        }
        do {
            try await owner.agentRecords?.recordAccepted(commandID: commandID, type: "seed", sessionID: id)
        } catch {
            CrowLog.info("[Manager] brief receipt for \(id.uuidString) wasn't stored: \(error.localizedDescription)")
        }
        return true
    }

    /// Wait for the runner to connect, up to `attachWait`.
    func waitForRunner(_ id: UUID, runtime: any AgentRuntimeControl) async -> Bool {
        let deadline = sdkTiming.now().addingTimeInterval(sdkTiming.attachWait)
        while true {
            let info = runtime.runnerInfo(session: id)
            if info.state == .running, info.connected { return true }
            if info.state == .stopped || sdkTiming.now() >= deadline { return false }
            await sdkTiming.sleep(sdkTiming.poll)
        }
    }

    /// The Manager can't run on the SDK: put it on the terminal runtime and
    /// open its terminal, seeded with `brief` as a terminal Manager is. The
    /// operator is told, and told when its terminal Codex can't resume its
    /// thread (crow#1874), so that terminal doesn't continue the conversation
    /// (`RuntimeSwitchController.codexManagerNotice(for:)`).
    private func moveToTerminal(_ id: UUID, why: String, brief: String?) -> ManagerSDKLaunchOutcome {
        guard let session = appState.sessions.first(where: { $0.id == id }) else { return .failed(why) }
        guard session.agentRuntime == .sdk else { return .movedToTerminal(why) }
        CrowLog.info("[Manager] \(session.name) can't run on the SDK runtime (\(why)); moving it to a terminal")
        let notice = owner.runtimeSwitch.codexManagerNotice(for: session)
        do {
            try owner.runtimeSwitch.finishOnTerminal(id, openTerminal: false)
            if session.status != .completed, session.status != .archived {
                _ = try openManagerAgentTerminal(sessionID: id, initialPrompt: brief)
            }
        } catch {
            let text = "The SDK runtime didn't start for this Manager (\(why)), and Crow couldn't open a terminal for it "
                + "either: \(error.localizedDescription)"
            owner.onRuntimeSwitchProblem?(session, text)
            return .failed(text)
        }
        if let notice {
            owner.onRuntimeSwitchProblem?(
                session, "The SDK runtime didn't start for this Manager (\(why)), so it runs in a terminal again, but "
                    + notice)
            return .movedToTerminal(why)
        }
        owner.onRuntimeSwitchProblem?(
            session, "The SDK runtime didn't start for this Manager, so it runs in a terminal again, resuming its "
                + "conversation: \(why)")
        return .movedToTerminal(why)
    }

    /// Wait up to `launchWait` for the Manager's launch. Nil when none runs.
    func awaitLaunch(_ id: UUID) async -> ManagerSDKLaunchOutcome? {
        guard let task = sdkLaunches[id] else { return nil }
        let wait = sdkTiming.launchWait
        let sleep = sdkTiming.sleep
        return await withTaskGroup(of: ManagerSDKLaunchOutcome?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                await sleep(.seconds(wait))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: - Restart and exit

    /// `crow restart-manager` for an SDK primary Manager: stop its runner and
    /// start a new one, resuming the same conversation by id. A runner that
    /// won't stop is reported and left running: never a runtime change.
    func restartSDKManager() {
        let id = AppState.managerSessionID
        guard let runtime = owner.agentRuntime else { return }
        appState.managerProcessExited = false
        sdkLaunching.insert(id)
        CrowLog.info("[CrowTelemetry manager:restart] runtime=sdk")
        Task { @MainActor [weak self] in
            do {
                try await runtime.stop(session: id, reason: "stopped")
            } catch {
                guard let self else { return }
                self.sdkLaunching.remove(id)
                let text = "Crow couldn't stop the Manager's SDK runner to restart it: \(error.localizedDescription). "
                    + "It wasn't restarted; try again in a moment."
                CrowLog.info("[Manager] \(text)")
                if let session = self.appState.sessions.first(where: { $0.id == id }) {
                    self.owner.onRuntimeSwitchProblem?(session, text)
                }
                self.sdkRunnerStatusChanged(id)
                return
            }
            guard let self else { return }
            self.sdkLaunching.remove(id)
            self.launchSDKManager(id, brief: nil)
        }
    }

    /// The SDK primary Manager's runner changed state: its "Manager process
    /// exited" flag follows the runner, as a terminal Manager's follows its
    /// pane (`armManagerExitMonitor`). A launch or restart in flight, or a
    /// runtime switch, is not an exit.
    func sdkRunnerStatusChanged(_ id: UUID) {
        guard id == AppState.managerSessionID, usesSDK(id), let runtime = owner.agentRuntime,
              !sdkLaunching.contains(id), !owner.runtimeSwitch.isSwitching(id) else { return }
        let exited = runtime.runnerInfo(session: id).state == .stopped
        if appState.managerProcessExited != exited { appState.managerProcessExited = exited }
    }

    // MARK: - Terminal

    /// Open the Manager's agent terminal: its launch resumes the conversation
    /// by id (`managerCommand`). One per Manager: an open one is kept. Used
    /// when a Manager leaves the SDK (switch, fallback, flag off).
    @discardableResult
    func openManagerAgentTerminal(sessionID id: UUID, initialPrompt: String? = nil) throws -> UUID {
        guard let session = appState.sessions.first(where: { $0.id == id }) else {
            throw RuntimeSwitchError.sessionNotFound
        }
        let existing = appState.terminals(for: id)
        if let pane = existing.first(where: { $0.isAgentSurface(session: session) }) { return pane.id }
        guard let cwd = owner.managerRuntimeCwd(session) else {
            throw RuntimeSwitchError.terminalUnavailable(
                sessionID: id, why: "Crow can't find the development root to open the Manager's terminal in.")
        }
        if id != AppState.managerSessionID, let root = owner.managerDevRoot(),
           cwd == ManagerIdentity.directory(devRoot: root, sessionID: id) {
            ManagerIdentity.prepareDirectory(at: cwd, orchestrationRoot: root)
        }
        let terminal = createManagerTerminal(
            session: session, cwd: cwd, initialPrompt: initialPrompt, preserving: existing)
        appState.activeTerminalID[id] = terminal.id
        if id == AppState.managerSessionID {
            appState.managerProcessExited = false
            armManagerExitMonitor()
        }
        return terminal.id
    }

    /// Close a Manager's agent terminal (`isAgentSurface`), keeping its Shell
    /// tabs: the SDK runner takes over. Returns the terminals closed.
    @discardableResult
    func closeManagerAgentTerminal(
        _ id: UUID, destroy: (SessionTerminal) -> Void = { TerminalRouter.destroy($0) }
    ) -> [SessionTerminal] {
        guard let session = appState.sessions.first(where: { $0.id == id }) else { return [] }
        let (panes, keep) = Self.extraManagerHandoffSplit(terminals: appState.terminals(for: id), session: session)
        guard !panes.isEmpty else { return [] }
        if id == AppState.managerSessionID { TmuxBackend.shared.stopManagerExitMonitor() }
        for terminal in panes {
            appState.terminalReadiness.removeValue(forKey: terminal.id)
            appState.autoLaunchTerminals.remove(terminal.id)
            appState.pendingLaunchCommands.removeValue(forKey: terminal.id)
            appState.remoteControlActiveTerminals.remove(terminal.id)
            appState.agentExitedTerminals.removeValue(forKey: terminal.id)
            destroy(terminal)
        }
        appState.terminals[id] = keep
        if let active = appState.activeTerminalID[id], panes.contains(where: { $0.id == active }) {
            appState.activeTerminalID[id] = keep.first?.id
        }
        let closed = Set(panes.map(\.id))
        store.mutate { data in data.terminals.removeAll { closed.contains($0.id) } }
        return panes
    }
}

// MARK: - SessionService facades

extension SessionService {
    /// Whether the session is a Manager on the SDK runtime.
    public func isSDKManager(_ sessionID: UUID) -> Bool { manager.usesSDK(sessionID) }

    /// crowd calls this once its SDK runtime supervisor has reattached the
    /// runners a previous crowd left and recovery has run. SDK Managers start
    /// then, never before.
    public func markSDKRuntimeReady() { manager.markSDKRuntimeReady() }

    /// The SDK runtime settings Managers read: a new Manager's runtime, and
    /// whether SDK Managers start. Tests point it at a temp config, never the
    /// live one (ADR 0012).
    public var managerSDKSettings: @MainActor () -> SDKRuntimeSettings {
        get { manager.sdkSettings }
        set { manager.sdkSettings = newValue }
    }

    /// Wait (bounded) for an SDK Manager's launch: what `create-manager`
    /// reports as `seeded`. Nil when no launch runs.
    public func awaitManagerLaunch(sessionID: UUID) async -> ManagerSDKLaunchOutcome? {
        await manager.awaitLaunch(sessionID)
    }

    /// Why a Manager that was just created didn't take its first prompt, once
    /// its launch is done (waited for, bounded); nil when it did. In a terminal
    /// it did when its brief was written and its pane opened: a terminal that
    /// tmux refused keeps its row, without a binding. Ask right after
    /// `createManagerSession`, without a suspension in between: a launch that
    /// is over has no outcome any more.
    public func managerSeedProblem(sessionID: UUID) async -> String? {
        for _ in 0..<ManagerJobRunner.launchWaits {
            switch await manager.awaitLaunch(sessionID) {
            case .running(seeded: true)?: return nil
            case .running?: return "The Manager's SDK runner didn't acknowledge its first prompt"
            case .failed(let why)?: return why
            case .movedToTerminal?: break
            case nil:
                if await agentRecords?.isAccepted(commandID: ManagerSessionController.seedCommandID(sessionID)) == true { return nil }
            }
            guard isSDKManager(sessionID) else {
                let pane = appState.sessions.first { $0.id == sessionID }
                    .flatMap { AgentStateReport.agentTerminal(for: $0, appState: appState) }
                return ManagerCreation.seeded(
                    promptGiven: true, briefWritten: FileManager.default.fileExists(atPath: TodoRPC.explorePromptPath(sessionID: sessionID)),
                    paneUp: pane?.tmuxBinding != nil)
                    ? nil : "The Manager's first prompt wasn't written, or its terminal never came up"
            }
        }
        return "The Manager's SDK runner hadn't acknowledged its first prompt in time"
    }

    /// For a Manager on the SDK runtime: once its launch is done (waited for,
    /// bounded), whether its runner acknowledged its brief (receipt
    /// `seed:<session>`). Nil for a Manager in a terminal, including one
    /// whose runner didn't start and went back to a terminal.
    public func sdkManagerSeeded(sessionID: UUID) async -> Bool? {
        let launch = await manager.awaitLaunch(sessionID)
        guard isSDKManager(sessionID) else { return nil }
        if case .running(seeded: let seeded)? = launch { return seeded == true }
        return await agentRecords?.isAccepted(commandID: ManagerSessionController.seedCommandID(sessionID)) ?? false
    }

    /// Deliver Crow-generated text (a `/crow-workspace` line, a Scratch
    /// brief) to an SDK Manager as one queued turn, through the session's
    /// input route (crow#1623). A stopped runner is started and a starting
    /// one waited for; an approval or question it holds is not answered for
    /// it, and refuses the text. `commandID` names the message: a caller
    /// that retries passes the same one, so it lands once.
    @discardableResult
    public func deliverToSDKManager(
        sessionID: UUID, text: String, origin: AgentInputOrigin, commandID: UUID = UUID()
    ) async throws -> AgentInputReceipt {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw AgentInputError.sessionNotFound
        }
        guard session.isManager, session.agentRuntime == .sdk else {
            throw AgentInputError.noRoute("\(session.name) isn't a Manager on the SDK runtime.")
        }
        guard let runtime = agentRuntime else {
            throw AgentInputError.noRoute("This Crow process doesn't run the SDK runtime, so it can't reach \(session.name).")
        }
        // Until crowd has reattached the runners a previous crowd left, a
        // start here could miss the one this Manager has. A caller that
        // holds its input (auto-dispatch) tries again.
        guard await manager.awaitSDKRuntimeReady(within: manager.sdkTiming.attachWait) else {
            throw AgentInputError.noRoute(
                "Crow is still reattaching SDK runners, so \(session.name) can't take input yet. Try again in a moment.")
        }
        if let launch = manager.sdkLaunches[sessionID] {
            _ = await launch.value
        } else if runtime.runnerInfo(session: sessionID).state == .stopped {
            // One the crash limit stopped waits for a message from the
            // operator (crow#2037, ``AgentInputOrigin/mayStartRunner(of:)``).
            if session.isAgentCrashStopped, !origin.endsStop {
                throw AgentInputError.noRoute(
                    "\(session.name)'s SDK runner kept failing, so Crow stopped it and doesn't start it for this. "
                        + "Send it a message (crow send) to start it again.")
            }
            // A completed Manager's runner isn't started for these lines
            // (work-on-issue, auto-dispatch, Scratch): only the operator's
            // own message brings a completed session's agent back
            // (crow#1685). An archived one is refused on delivery.
            if session.status == .completed {
                throw AgentInputError.noRoute(
                    "\(session.name) is completed and its SDK runner has stopped, so Crow doesn't start it for this. "
                        + "Send it a message (crow send) to bring its agent back, or move it back to active.")
            }
            do {
                _ = try await runtime.start(session: sessionID)
            } catch {
                throw AgentInputError.noRoute("\(session.name)'s SDK runner didn't start: \(error.localizedDescription)")
            }
        }
        _ = await manager.waitForRunner(sessionID, runtime: runtime)
        let router = AgentInputRouter(appState: appState, runtime: runtime)
        return try await router.deliver(
            sessionID: sessionID, text: text, mode: .queue, origin: origin, commandID: commandID)
    }
}
