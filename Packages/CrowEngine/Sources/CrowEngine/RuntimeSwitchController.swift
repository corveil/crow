#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import CrowClaude
import CrowCodex
import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

// Switch a work session between the terminal and the SDK runtime without
// losing its conversation (crow#1624, part of the SDK runtime epic #1612).
//
// The switch is the handoff's teardown and relaunch (`AgentHandoffController`)
// with the conversation kept: the old runtime stops, then the new one resumes
// the same conversation by id. Only one agent ever runs for the session: the
// SDK runner's `stop` returns once no process holds the transcript, and a
// terminal agent's processes are waited out (then killed) before the runner
// starts. Every switch sets `Session.resumeByID`, so a later terminal launch
// resumes by id rather than with `--continue`, which skips SDK-written
// conversations.
//
// Reached from `crow set-runtime` (the `set-runtime` RPC), the web header pill
// and row menu, `handoff-agent` on an SDK session, the SDK runner's
// crash-loop fallback, and the reconciler that moves SDK sessions back to the
// terminal when the global flag is turned off.
//
// Claude Code and Codex work sessions, reviews and Managers switch (Codex:
// crow#1874). A Codex thread is resumed by id on either runtime (`codex
// resume <id>` in the terminal, `thread/resume` in the runner), and Codex
// resumes it only in the folder and under the `model_provider` it was
// recorded with: the switch reads the thread's rollout and refuses one the
// other runtime would refuse, before anything stops. Both runtimes pick the
// provider alike (`CodexThreadProvider.threadProvider`) from the same
// gateway (`SessionService.codexCandidateGateway`: a Manager's by the Manager
// rule, any other session's by its workspace), so a thread either one
// recorded passes. On the SDK the runner reads the thread's earlier turns
// back from Codex when crowd's store has none (`import_history`).
// OpenCode sessions don't switch (crow#2039): each runtime keeps its
// conversations in a database of its own. Grok Build and Antigravity
// sessions don't either yet (crow#2042, crow#2044).

/// Why a runtime switch was refused or failed. A refusal changes nothing.
public enum RuntimeSwitchError: Error, LocalizedError, Equatable, RPCErrorCoded {
    case sessionNotFound
    /// The target is `sdk` and the global SDK runtime flag is off.
    case flagOff
    case notWorkSession(name: String, kind: String)
    /// A review clone couldn't be made safe for a terminal agent (crow#1635).
    /// The review stays on the SDK runtime.
    case reviewCloneUnsafe(name: String, why: String)
    /// The session's harness doesn't switch runtimes: Claude Code and Codex do.
    case agentNotSwitchable(name: String, agent: String)
    /// An OpenCode session never switches (crow#2039): the two runtimes keep
    /// their conversations in different OpenCode databases.
    case opencodeNotSwitchable(name: String)
    /// The Codex thread was recorded under another `model_provider` than the
    /// one the session's Codex runs under now (crow#1874): Codex resumes a
    /// thread only under its own. `gateway` names the gateway that routes the
    /// session's Codex (``RuntimeSwitchController/codexGateway(of:)``).
    case codexProviderMismatch(
        name: String, conversationID: String, recorded: String, current: String,
        gateway: String = CodexProviderChange.workspaceGateway)
    /// The Codex thread's rollout says the other runtime can't resume it here:
    /// recorded in another folder, a subagent's thread, or no provider.
    case codexThreadUnresumable(name: String, conversationID: String, why: String)
    /// Codex has archived the thread (its rollout is in `archived_sessions`),
    /// and the switch is to the terminal, whose restart resumes only a thread
    /// that isn't (crow#1874). To the SDK, the runner unarchives it.
    /// `providerChange` is set when the thread was also recorded under another
    /// `model_provider`, which the operator must route back too.
    case codexThreadArchived(name: String, conversationID: String, providerChange: CodexProviderChange? = nil)
    /// A completed or archived session can't start on the SDK runtime.
    case sessionClosed(name: String, status: String)
    case noWorktree(name: String)
    case noConversation(name: String)
    case noTranscript(name: String, conversationID: String)
    /// The agent is mid-turn and `force` wasn't given.
    case midTurn(name: String, why: String)
    case inProgress(name: String)
    /// tmux couldn't say what runs in a managed agent terminal, so the
    /// switch can't wait for that agent to exit before the runner starts.
    case terminalUnreadable(name: String)
    /// No SDK runtime supervisor on this host.
    case runtimeUnavailable
    /// The SDK runtime's event store couldn't be opened (crow#1677). Nothing
    /// changed: the session stays on its terminal.
    case eventStoreUnavailable(String)
    case stopFailed(String)
    /// The SDK runtime didn't start; the session is back on its terminal,
    /// resuming the same conversation.
    case startFailed(String)
    /// The SDK runtime didn't start, and a terminal Codex couldn't take the
    /// thread back (crow#1874: archived since, say): the session is on the
    /// terminal runtime with no terminal, and `advice` says why and what to run.
    case startFailedWithoutTerminal(why: String, advice: String)
    /// The same for a Codex Manager, which gets its terminal anyway (no verb
    /// would open one later): `notice` says that terminal doesn't continue
    /// the conversation, and why.
    case startFailedOnANewConversation(why: String, notice: String)
    /// No terminal could be opened for the session.
    case terminalUnavailable(sessionID: UUID, why: String)

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound:
            "Session not found."
        case .flagOff:
            "The SDK runtime is off. Turn it on in Settings → Experimental, or with crow agents set --sdk-runtime true."
        case .notWorkSession(let name, let kind):
            "Only work sessions, reviews and Managers switch runtimes in this release; \(name) is a \(kind) session."
        case .reviewCloneUnsafe(let name, let why):
            "Crow couldn't make \(name)'s review clone safe for a terminal agent: \(why) It stays on the SDK runtime."
        case .agentNotSwitchable(let name, let agent):
            "Only Claude Code and Codex sessions switch runtimes in this release; \(name) uses \(agent)."
        case .opencodeNotSwitchable(let name):
            "\(name) runs OpenCode, which doesn't switch runtimes. An Agent SDK session's conversation is in Crow's own "
                + "OpenCode database and a terminal one's is in yours, so neither can resume the other's, and two "
                + "OpenCodes on one database can both answer the same conversation. Nothing changed. Start a new "
                + "session on the other runtime instead."
        case .codexProviderMismatch(let name, let id, let recorded, let current, let gateway):
            "\(name)'s Codex conversation \(id) was recorded under the model provider '\(recorded)', but its Codex "
                + "runs under '\(current)' now, and Codex resumes a conversation only under the provider it was "
                + "recorded under. Nothing changed. Route \(gateway) for Codex as it was when the "
                + "conversation started, then switch again."
        case .codexThreadUnresumable(let name, let id, let why):
            "Crow can't resume \(name)'s Codex conversation \(id) on the other runtime: \(why). Nothing changed."
        case .codexThreadArchived(let name, let id, nil):
            "\(name)'s Codex conversation \(id) is archived, and a terminal Codex resumes only a conversation that "
                + "isn't. Nothing changed. Run codex unarchive \(id), then switch again."
        case .codexThreadArchived(let name, let id, let change?):
            "\(name)'s Codex conversation \(id) is archived, and a terminal Codex resumes only a conversation that "
                + "isn't. It was also recorded under the model provider '\(change.recorded)', but its Codex runs "
                + "under '\(change.current)' now, and Codex resumes a conversation only under the provider it was "
                + "recorded under. Nothing changed. Run codex unarchive \(id) and route \(change.gateway) for "
                + "Codex as it was when the conversation started, then switch again."
        case .sessionClosed(let name, let status):
            "\(name) is \(status), so it can't start on the SDK runtime."
        case .noWorktree(let name):
            "\(name) has no worktree to run its agent in."
        case .noConversation(let name):
            "\(name) has no conversation yet, so there is nothing to resume on the other runtime. Let its agent start first."
        case .noTranscript(let name, let id):
            "Crow can't find the transcript of \(name)'s conversation \(id), so it can't resume it on the other runtime."
        case .midTurn(let name, let why):
            // The web pill matches "mid-turn" to offer "Switch anyway".
            "\(name) is mid-turn (\(why)). Wait for the turn to end, or switch anyway with --force."
        case .inProgress(let name):
            "\(name) is already switching runtimes."
        case .terminalUnreadable(let name):
            "Crow couldn't read \(name)'s agent terminal from tmux, so it can't make sure that agent has exited "
                + "before the SDK runtime takes over. Nothing changed; try again in a moment."
        case .runtimeUnavailable:
            "This host has no SDK runtime: runtime switches run in crowd."
        case .eventStoreUnavailable(let why):
            "\(why) Nothing changed: the session stays on the terminal runtime."
        case .stopFailed(let why):
            "The SDK runtime didn't stop: \(why)"
        case .startFailed(let why):
            "The SDK runtime didn't start: \(why) The session stays on the terminal runtime and resumes its conversation there."
        case .startFailedWithoutTerminal(let why, let advice):
            "The SDK runtime didn't start: \(why) Crow put the session back on the terminal runtime without opening a "
                + "terminal: \(advice)"
        case .startFailedOnANewConversation(let why, let notice):
            "The SDK runtime didn't start: \(why) Crow put the Manager back on the terminal runtime, but \(notice)"
        case .terminalUnavailable(let id, let why):
            "\(why) Crow couldn't open a terminal for the session either: run crow relaunch-agent --session \(id.uuidString)."
        }
    }

    public var rpcErrorCode: Int {
        self == .sessionNotFound ? RPCErrorCode.invalidParams : RPCErrorCode.applicationError
    }
}

/// A Codex thread's recorded `model_provider` and the one the session's Codex
/// runs under now, when they differ (crow#1874), and the gateway that routes
/// the session's Codex (``RuntimeSwitchController/codexGateway(of:)``).
public struct CodexProviderChange: Sendable, Equatable {
    public var recorded: String
    public var current: String
    public var gateway: String

    /// What routes a work session's or a review's Codex.
    public static let workspaceGateway = "the workspace's gateway"

    public init(recorded: String, current: String, gateway: String = CodexProviderChange.workspaceGateway) {
        self.recorded = recorded
        self.current = current
        self.gateway = gateway
    }
}

/// What a switch did: the `set-runtime` RPC's result.
public struct RuntimeSwitchResult: Sendable, Equatable {
    public var sessionID: UUID
    public var runtime: AgentRuntime
    public var conversationID: String?
    /// False when the session was already on the target runtime.
    public var changed: Bool
    /// The managed terminal the switch opened (to the terminal runtime).
    public var terminalID: UUID?

    public var json: [String: JSONValue] {
        var out: [String: JSONValue] = [
            "session_id": .string(sessionID.uuidString),
            "agent_runtime": .string(runtime.rawValue),
            "conversation_id": conversationID.map { .string($0) } ?? .null,
            "changed": .bool(changed),
        ]
        if let terminalID { out["terminal_id"] = .string(terminalID.uuidString) }
        return out
    }
}

@MainActor
final class RuntimeSwitchController {
    /// What the switch reads from and does to the host. Tests replace it, so
    /// a switch never reads live config, transcripts, tmux or processes
    /// (ADR 0012).
    struct Ports {
        /// `AppConfig.sdkRuntime.enabled`.
        var sdkRuntimeEnabled: @MainActor () -> Bool
        /// The conversation's transcript is on disk for this worktree, as the
        /// session's own harness writes it (`HarnessTranscriptLocator`):
        /// Claude Code's JSONL, Codex's rollout (crow#1874).
        var transcriptExists: @MainActor (_ agent: AgentKind, _ conversationID: String, _ cwd: String) -> Bool
        /// The shell pid in a terminal's pane.
        var panePID: @MainActor (SessionTerminal) -> Int32?
        var destroyTerminal: @MainActor (SessionTerminal) -> Void
        /// Every pane's foreground command, for `agent_state`.
        var paneCommands: @MainActor () -> [UUID: String]?
        var processes: any AgentProcessTable
        var now: @Sendable () -> Date
        var sleep: @Sendable (Duration) async -> Void
        /// Make a review's clone safe for a terminal agent before its TUI
        /// starts (crow#1635): the re-strip, the bundled `settings.json` and
        /// Crow's hooks (`ReviewSessionController.prepareCloneForTerminal`).
        var prepareReviewTerminal: @MainActor (Session, SessionWorktree?) throws -> Void = { session, worktree in
            try ReviewSessionController.prepareCloneForTerminal(
                session: session, worktree: worktree, devRoot: ConfigStore.loadDevRoot(),
                crowPath: ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot()))
        }
        /// A Codex thread's `session_meta` (crow#1874): the folder, provider
        /// and source its rollout records, as the terminal restart reads them
        /// (`CodexSessionThread`).
        var codexRollout: @MainActor (_ conversationID: String) -> CodexRolloutMeta? = { id in
            CodexSessionThread.meta(conversationID: id, sessionsDir: CodexHome.sessionsDir())
        }
        /// The same, for a thread Codex has archived: its rollout is in
        /// `archived_sessions`, where ``transcriptExists`` doesn't look.
        var codexArchivedRollout: @MainActor (_ conversationID: String) -> CodexRolloutMeta? = { id in
            CodexSessionThread.archivedMeta(conversationID: id, archivedDir: CodexHome.archivedSessionsDir())
        }
        /// The `model_provider` a Codex session's thread runs under on either
        /// runtime (`SessionService.codexThreadProvider(for:)`).
        var codexProvider: @MainActor (SessionService, Session) -> String = { owner, session in
            owner.codexThreadProvider(for: session)
        }

        static var live: Ports {
            Ports(
                sdkRuntimeEnabled: {
                    ConfigStore.loadDevRoot().flatMap { ConfigStore.loadConfig(devRoot: $0) }?.sdkRuntime.enabled ?? false
                },
                transcriptExists: { agent, id, cwd in
                    HarnessTranscriptLocator.path(kind: agent, conversationID: id, cwd: cwd) != nil
                },
                panePID: { TerminalRouter.panePID($0) },
                destroyTerminal: { TerminalRouter.destroy($0) },
                paneCommands: { TerminalRouter.paneCurrentCommands() },
                processes: LiveAgentProcessTable(),
                now: { Date() },
                sleep: { try? await Task.sleep(for: $0) })
        }
    }

    /// The switch's waits. With the supervisor's own (`AgentRuntimeSupervisor.Timing`)
    /// they bound one `set-runtime` call, which the clients give 90 s
    /// (`SetRuntime.clientTimeoutSeconds`, `RPC_TIMEOUTS_MS['set-runtime']`):
    /// - SDK → terminal with `--force`: an interrupt the runner doesn't
    ///   answer (`command`, 30 s), then `stop` (`stopWait` 8 s + `killGrace`
    ///   5 s), then a terminal: about 45 s.
    /// - Terminal → SDK: two tmux reads (`retry`), `exitWait` + `killWait`
    ///   (10 s), then a `start` that waits out an old runner (`startWait`
    ///   8 s), doesn't connect (`startConnect` 15 s) and is killed
    ///   (`killGrace` 5 s), then the rollback's terminal: about 40 s.
    struct Timing {
        /// How long a terminal agent gets to exit after its window closes,
        /// the same budget the SDK runner's stop gives `claude`.
        var exitWait: TimeInterval = 8
        /// After SIGKILL, how long to wait for the kernel to finish.
        var killWait: TimeInterval = 2
        var poll: Duration = .milliseconds(100)
        /// A tmux read that fails is tried once more after this long, as the
        /// supervisor's live-terminal check does.
        var retry: Duration = .milliseconds(250)
    }

    unowned let owner: SessionService
    var ports: Ports = .live
    var timing = Timing()
    private var appState: AppState { owner.appState }
    private var store: JSONStore { owner.store }

    /// Sessions a switch is running for. A second switch is refused.
    private var switching: Set<UUID> = []
    /// SDK sessions the flag-off reconciler waits on: busy when it last
    /// looked, checked again on each runner status change.
    private(set) var waitingForIdle: Set<UUID> = []
    /// Sessions whose flag-off move the operator was told didn't finish;
    /// cleared when it does, so each problem is reported once.
    private var reportedProblems: Set<UUID> = []

    init(owner: SessionService) { self.owner = owner }

    // MARK: - Switch

    func setRuntime(sessionID: UUID, to target: AgentRuntime, force: Bool) async throws -> RuntimeSwitchResult {
        guard let session = session(sessionID) else { throw RuntimeSwitchError.sessionNotFound }
        if session.agentRuntime == target {
            return RuntimeSwitchResult(
                sessionID: sessionID, runtime: target, conversationID: session.harnessConversationID, changed: false)
        }
        guard switching.insert(sessionID).inserted else { throw RuntimeSwitchError.inProgress(name: session.name) }
        defer { switching.remove(sessionID) }

        _ = try checkSwitch(session, to: target)
        if target == .sdk, let runtime = owner.agentRuntime {
            // Before anything changes (crow#1677): a runner whose events can't
            // be stored runs an agent nobody can see, so the switch stops here.
            do {
                try await runtime.openEventStore()
            } catch {
                throw RuntimeSwitchError.eventStoreUnavailable(error.localizedDescription)
            }
        }
        let busy = await midTurn(session)
        if let busy, !force { throw RuntimeSwitchError.midTurn(name: session.name, why: busy) }
        // The awaits above let other work run (the flag may have turned off,
        // the session closed or lost its conversation): start from the
        // session as it is now, and refuse it again if it no longer passes.
        guard let current = self.session(sessionID) else { throw RuntimeSwitchError.sessionNotFound }
        guard current.agentRuntime != target else {
            return RuntimeSwitchResult(
                sessionID: sessionID, runtime: target, conversationID: current.harnessConversationID, changed: false)
        }
        let conversation = try checkSwitch(current, to: target)
        let result: RuntimeSwitchResult
        switch target {
        case .terminal:
            result = try await sdkToTerminal(current, conversationID: conversation, interrupt: busy != nil)
        case .sdk:
            result = try await terminalToSDK(current, conversationID: conversation)
        }
        CrowLog.info("[CrowTelemetry runtime:switch] session=\(sessionID.uuidString) to=\(target.rawValue) "
            + "conversation=\(conversation) force=\(force) terminal=\(result.terminalID?.uuidString ?? "-")")
        return result
    }

    /// The session kinds `set-runtime` moves for some harness: work sessions,
    /// reviews (crow#1635) and Managers (crow#1634), which run in their own
    /// folder, not a worktree. A scheduled job runs on the SDK (#1633) but
    /// doesn't switch: its runner sends one prompt per turn.
    nonisolated static let switchableKinds: Set<SessionKind> = [.work, .review, .manager]

    /// The harnesses `set-runtime` moves, each for every kind in
    /// ``switchableKinds``: Claude Code, and Codex (crow#1874), whose
    /// reviews, Managers and jobs run on the SDK too (crow#1875). The web
    /// UI's pill follows this through `Session.runtimeSwitchable` (crow#1873).
    /// Not OpenCode (crow#2039): its SDK conversations are in Crow's own
    /// database, which a terminal `opencode` doesn't read, and a terminal
    /// OpenCode opened on that database could resume a conversation its server
    /// still runs, which runs the same turn twice (anomalyco/opencode#51213).
    /// ``RuntimeSwitchError/opencodeNotSwitchable(name:)`` says so.
    /// Not Grok Build yet (crow#2042): two Groks on one conversation corrupt
    /// it (crow#2040), and nothing here checks for the other one. The same for
    /// Antigravity (crow#2044), which has no lock on a conversation (crow#2043).
    nonisolated static let switchableAgents: Set<AgentKind> = [.claudeCode, .codex]

    /// Whether a switch runs for the session now.
    func isSwitching(_ id: UUID) -> Bool { switching.contains(id) }

    /// The refusals, in order. Returns the conversation to resume.
    private func checkSwitch(_ session: Session, to target: AgentRuntime) throws -> String {
        if target == .sdk, !ports.sdkRuntimeEnabled() { throw RuntimeSwitchError.flagOff }
        guard Self.switchableKinds.contains(session.kind) else {
            throw RuntimeSwitchError.notWorkSession(name: session.name, kind: session.kind.rawValue)
        }
        guard session.agentKind != .openCode else {
            throw RuntimeSwitchError.opencodeNotSwitchable(name: session.name)
        }
        guard Self.switchableAgents.contains(session.agentKind) else {
            throw RuntimeSwitchError.agentNotSwitchable(name: session.name, agent: session.agentKind.rawValue)
        }
        if target == .sdk, session.status == .completed || session.status == .archived {
            throw RuntimeSwitchError.sessionClosed(name: session.name, status: session.status.rawValue)
        }
        // A Codex thread resumes only in its own folder, so a Codex Manager's
        // is checked against the folder its runner or terminal will run in
        // (`managerRunnerCwd`), not one its agent pane had of its own.
        let folder = session.isManager
            ? (session.agentKind == .codex ? owner.managerRunnerCwd(session) : owner.managerRuntimeCwd(session))
            : appState.primaryWorktree(for: session.id)?.worktreePath
        guard let folder else {
            throw RuntimeSwitchError.noWorktree(name: session.name)
        }
        guard let conversation = HarnessConversationID.sanitize(session.harnessConversationID, rejecting: session.id) else {
            throw RuntimeSwitchError.noConversation(name: session.name)
        }
        // The live port finds the transcript in any project folder when it
        // isn't under `folder`'s: a conversation that ran elsewhere (the
        // primary Manager before it moved to the development root, crow#1348)
        // keeps its transcript there, and Claude Code resumes it by id.
        if session.agentKind == .codex {
            try checkCodexConversation(session, conversationID: conversation, folder: folder, to: target)
            return conversation
        }
        guard ports.transcriptExists(session.agentKind, conversation, folder) else {
            throw RuntimeSwitchError.noTranscript(name: session.name, conversationID: conversation)
        }
        return conversation
    }

    /// A Codex conversation's rollout, and whether the `target` runtime can
    /// resume it (crow#1874). One Codex has archived is in
    /// `archived_sessions`: the runner's resume unarchives it, as T3 Code's
    /// does, but a terminal restart (`CodexSessionThread.resumeID`) reads only
    /// `sessions` and would start another thread, so that way the operator
    /// unarchives it first. The rollout is checked as any other first, so the
    /// refusal names everything that stands in the way: one a terminal couldn't
    /// resume unarchived either says so, and one under another provider names
    /// that change with the unarchive.
    private func checkCodexConversation(
        _ session: Session, conversationID: String, folder: String, to target: AgentRuntime
    ) throws {
        guard ports.transcriptExists(.codex, conversationID, folder) else {
            guard let archived = ports.codexArchivedRollout(conversationID) else {
                throw RuntimeSwitchError.noTranscript(name: session.name, conversationID: conversationID)
            }
            guard target == .terminal else {
                try checkCodexThread(session, conversationID: conversationID, folder: folder, meta: archived)
                return
            }
            var change: CodexProviderChange?
            do {
                try checkCodexThread(session, conversationID: conversationID, folder: folder, meta: archived)
            } catch RuntimeSwitchError.codexProviderMismatch(_, _, let recorded, let current, let gateway) {
                change = CodexProviderChange(recorded: recorded, current: current, gateway: gateway)
            }
            throw RuntimeSwitchError.codexThreadArchived(
                name: session.name, conversationID: conversationID, providerChange: change)
        }
        guard let meta = ports.codexRollout(conversationID) else {
            throw RuntimeSwitchError.codexThreadUnresumable(
                name: session.name, conversationID: conversationID,
                why: "its rollout has no session_meta line Crow can read")
        }
        try checkCodexThread(session, conversationID: conversationID, folder: folder, meta: meta)
    }

    /// Why a terminal Codex can't take a Codex session's thread back now, as
    /// ``codexTerminalAdvice(_:sessionID:)`` names it, or nil when it can or
    /// the session isn't one (crow#1874). The paths that open a terminal
    /// without `checkSwitch` (a failed start's rollback, the crash-loop
    /// fallback, a Manager's refused start) ask first: that terminal would
    /// start or adopt another thread while Crow says it resumed this one.
    /// That covers every kind that switches, each checked in its own folder as
    /// `checkSwitch` would. A work session or a review then gets no terminal;
    /// a Manager gets its terminal anyway, since no verb would open one later
    /// (`relaunch-agent` refuses Managers, `restart-manager` takes only the
    /// primary), and its notice says that terminal doesn't continue the
    /// conversation when it doesn't: a Manager's launch resumes some threads
    /// this refuses (``codexManagerNotice(_:for:)``). A rollout gone from both
    /// folders isn't one of these: as for Claude Code, there is nothing to
    /// take back.
    func codexTerminalRefusal(_ session: Session) -> RuntimeSwitchError? {
        let folder = session.isManager
            ? owner.managerRunnerCwd(session)
            : appState.primaryWorktree(for: session.id)?.worktreePath
        guard session.agentKind == .codex, Self.switchableKinds.contains(session.kind),
              let conversation = HarnessConversationID.sanitize(session.harnessConversationID, rejecting: session.id),
              let folder
        else { return nil }
        do {
            try checkCodexConversation(session, conversationID: conversation, folder: folder, to: .terminal)
            return nil
        } catch let refusal as RuntimeSwitchError where Self.codexTerminalAdvice(refusal, sessionID: session.id) != nil {
            return refusal
        } catch {
            return nil
        }
    }

    /// A Codex thread resumes on the other runtime only where Codex would
    /// take it (crow#1874): recorded in this worktree, a root thread rather
    /// than a subagent's, and under the `model_provider` the session's Codex
    /// runs under on either runtime. Refused here, nothing has stopped. The
    /// terminal restart (`CodexSessionThread.resumeID`) would otherwise start
    /// a fresh thread or pick another, and the runner's `thread/resume` would
    /// fail ("Cannot change this thread's model provider"). The provider is
    /// named only when it is all that stands in the way, so routing the
    /// gateway as it was then resumes the thread. The refusal names that
    /// gateway (``codexGateway(of:)``).
    private func checkCodexThread(
        _ session: Session, conversationID: String, folder: String, meta: CodexRolloutMeta
    ) throws {
        let provider = ports.codexProvider(owner, session)
        guard let why = CodexSessionThread.ineligibility(meta, cwd: folder, provider: provider) else { return }
        if let recorded = meta.modelProvider, recorded != provider,
           CodexSessionThread.ineligibility(meta, cwd: folder, provider: recorded) == nil {
            throw RuntimeSwitchError.codexProviderMismatch(
                name: session.name, conversationID: conversationID, recorded: recorded, current: provider,
                gateway: Self.codexGateway(of: session))
        }
        throw RuntimeSwitchError.codexThreadUnresumable(name: session.name, conversationID: conversationID, why: why)
    }

    /// The gateway that routes `session`'s Codex on either runtime, as a
    /// refusal names it (`SessionService.codexCandidateGateway`): a work
    /// session's or a review's workspace's, an untagged Manager's the Manager
    /// gateway, a tagged one's its workspace's (CROW-1478).
    nonisolated static func codexGateway(of session: Session) -> String {
        guard session.isManager else { return CodexProviderChange.workspaceGateway }
        return session.managerWorkspaceTag == nil
            ? "the Manager gateway (crow gateway set --manager)" : "its workspace's gateway"
    }

    /// Why the session's agent is mid-turn, or nil when it isn't. An SDK
    /// session is mid-turn while a run is active, a request is pending, or
    /// background work its runner runs would end with it (crow#1696); a
    /// terminal one while its hooks say working, waiting with a prompt open,
    /// or its `agent_state` is `starting`.
    private func midTurn(_ session: Session) async -> String? {
        switch session.agentRuntime {
        case .sdk:
            return await sdkBusy(session.id)
        case .terminal:
            let hook = appState.existingHookState(for: session.id)
            if hook?.activityState == .working { return "its agent is working" }
            if hook?.activityState == .waiting, hook?.pendingNotification != nil {
                return "its agent is waiting for an answer"
            }
            let state = AgentReadiness.state(
                AgentStateReport.inputs(for: session, appState: appState, paneCommands: ports.paneCommands()),
                now: ports.now())
            return state == .starting ? "its agent is starting" : nil
        }
    }

    private func sdkBusy(_ id: UUID) async -> String? {
        guard let runtime = owner.agentRuntime else { return nil }
        let info = await runtime.status(session: id)
        if info.turnState == "running" { return "a turn is running" }
        if !info.pendingRequests.isEmpty {
            let n = info.pendingRequests.count
            return "it is waiting on \(n) request\(n == 1 ? "" : "s")"
        }
        // Background work outlives its turn, and stopping the runner ends it
        // (crow#1696). A forced switch goes ahead and records it interrupted.
        if !info.liveTasks.isEmpty {
            let n = info.liveTasks.count
            return "\(n) background task\(n == 1 ? " is" : "s are") still running"
        }
        return nil
    }

    // MARK: SDK → terminal

    private func sdkToTerminal(_ session: Session, conversationID: String, interrupt: Bool) async throws -> RuntimeSwitchResult {
        guard let runtime = owner.agentRuntime else { throw RuntimeSwitchError.runtimeUnavailable }
        // A review's clone is made safe first (crow#1635): a clone that can't
        // be is refused here, with the runner still running. `finishOnTerminal`
        // does it again before the session moves, for what the agent checked
        // out in between.
        try prepareReviewForTerminal(session)
        try await stopSDK(session.id, runtime: runtime, interrupt: interrupt)
        // Nothing runs a completed or archived session, whichever path moves
        // it (this, the crash fallback, the flag-off reconciler): it moves to
        // the terminal runtime with no terminal; `crow relaunch-agent` starts one.
        let terminalID = try finishOnTerminal(session.id, openTerminal: !Self.isClosed(session))
        return RuntimeSwitchResult(
            sessionID: session.id, runtime: .terminal, conversationID: conversationID, changed: true,
            terminalID: terminalID)
    }

    /// Interrupt the turn when asked, then stop the runner. `stop` returns
    /// once no process holds the transcript (it waits up to 8 s, then kills
    /// the group), so the terminal can resume it.
    private func stopSDK(_ id: UUID, runtime: any AgentRuntimeControl, interrupt: Bool) async throws {
        if interrupt {
            // Best effort: the stop below ends the turn regardless.
            try? await runtime.interrupt(session: id, commandID: "switch-\(UUID().uuidString.lowercased())")
        }
        do {
            try await runtime.stop(session: id, reason: "flipped")
        } catch {
            throw RuntimeSwitchError.stopFailed(error.localizedDescription)
        }
    }

    /// The permission mode a session lands on the terminal with.
    enum TerminalPermissionMode: Equatable {
        /// The mode the conversation ran in on the SDK, or the work default
        /// when none is stored (a session coming off the SDK).
        case conversation
        /// Exactly this, nil included: what a terminal session had before a
        /// switch to the SDK that didn't happen. The runner may have stored a
        /// mode before it failed; it doesn't stick.
        case restore(String?)
    }

    /// The terminal half every SDK-to-terminal path shares (the switch, its
    /// rollback, `handoff-agent` and the crash-loop fallback): the terminal
    /// runtime, resume by id, the permission mode, fresh hook state, and a
    /// managed terminal whose launch (`ClaudeCodeAgent.autoLaunchCommand`)
    /// resumes the conversation by id. Returns the terminal's id, nil when
    /// `openTerminal` is false.
    ///
    /// A review's clone is made safe before anything changes, whether or not
    /// a terminal opens now (crow#1635): a later `crow relaunch-agent` starts
    /// Claude Code straight in the clone. A clone that can't be made safe
    /// throws ``RuntimeSwitchError/reviewCloneUnsafe(name:why:)`` and the
    /// review stays on the SDK runtime.
    ///
    /// An OpenCode Manager's conversation is set aside (crow#2039): it is in
    /// Crow's own database, and `opencode --session` with its id fails in a
    /// terminal, so its terminal starts a new one. A handoff keeps the id
    /// (`keepConversation`), which its brief names before the new agent drops
    /// it.
    @discardableResult
    func finishOnTerminal(
        _ id: UUID, openTerminal: Bool, permissionMode: TerminalPermissionMode = .conversation,
        keepConversation: Bool = false
    ) throws -> UUID? {
        guard let idx = appState.sessions.firstIndex(where: { $0.id == id }) else {
            throw RuntimeSwitchError.sessionNotFound
        }
        try prepareReviewForTerminal(appState.sessions[idx])
        var session = appState.sessions[idx]
        if session.agentKind == .openCode, session.isManager, session.agentRuntime == .sdk, !keepConversation {
            session.setAsideHarnessConversation()
        }
        session.agentRuntime = .terminal
        session.resumeByID = true
        switch permissionMode {
        case .conversation:
            if session.agentPermissionMode == nil {
                session.agentPermissionMode = AgentRuntimePermissionMode.initial(
                    for: session.kind, coderViewAutoPermissionMode: appState.coderViewAutoPermissionMode,
                    reviewAutoPermissionMode: appState.reviewAutoPermissionMode,
                    managerAutoPermissionMode: appState.managerAutoPermissionMode)
            }
        case .restore(let mode):
            session.agentPermissionMode = mode
        }
        session.updatedAt = ports.now()
        appState.sessions[idx] = session
        persistRuntime(session)
        appState.resetHookStateForAgentRelaunch(sessionID: id)
        // What the status publisher derived from the runner (crow#1621) is the
        // SDK runtime's. The terminal agent's hooks report from here on, so
        // drop it now, as the publisher's retire would: a retire that ran
        // later would set the terminal agent's activity back to idle.
        if let hook = appState.existingHookState(for: id) {
            hook.runtimeStatus = nil
            if hook.usageLimit?.source == .runtime { hook.usageLimit = nil }
        }
        guard openTerminal else { return nil }
        return try openManagedTerminal(id)
    }

    /// A review's clone made safe for a terminal agent (crow#1635, D6): the
    /// re-strip, the bundled settings.json and Crow's hooks. Every path that
    /// moves a review onto the terminal runtime runs it first. Other kinds
    /// pass.
    private func prepareReviewForTerminal(_ session: Session) throws {
        guard session.kind == .review else { return }
        do {
            try ports.prepareReviewTerminal(session, appState.primaryWorktree(for: session.id))
        } catch {
            throw RuntimeSwitchError.reviewCloneUnsafe(name: session.name, why: error.localizedDescription)
        }
    }

    /// A managed agent terminal for the session, launched by `launchAgent`
    /// once its shell is ready (the restored-terminal path, so the command
    /// carries the env prefix, gateway env and remote-control args). One per
    /// session: a managed terminal that is already there is kept. A Manager
    /// gets its own agent terminal, whose command resumes the conversation
    /// by id (crow#1634).
    private func openManagedTerminal(_ id: UUID) throws -> UUID {
        if session(id)?.isManager == true { return try owner.manager.openManagerAgentTerminal(sessionID: id) }
        if let existing = appState.terminals(for: id).first(where: \.isManaged) { return existing.id }
        guard let session = session(id), appState.isReadyToLaunchAgent(session),
              let worktree = appState.primaryWorktree(for: id), !worktree.worktreePath.isEmpty else {
            throw RuntimeSwitchError.terminalUnavailable(sessionID: id, why: "The session has no worktree with a branch to open a terminal in.")
        }
        let raw = SessionTerminal(
            sessionID: id, name: session.agentKind.displayName, cwd: worktree.worktreePath,
            command: nil, isManaged: true)
        // Seeded before register, as `relaunch-agent` does: `.shellReady`
        // must find both or `launchAgent` does nothing.
        appState.terminalReadiness[raw.id] = .uninitialized
        appState.autoLaunchTerminals.insert(raw.id)
        let prepared = owner.prepareTerminal(raw, trackReadiness: true)
        guard prepared.tmuxBinding != nil else {
            appState.terminalReadiness.removeValue(forKey: raw.id)
            appState.autoLaunchTerminals.remove(raw.id)
            throw RuntimeSwitchError.terminalUnavailable(sessionID: id, why: "tmux didn't open a window for the session.")
        }
        appState.terminals[id, default: []].append(prepared)
        appState.activeTerminalID[id] = prepared.id
        store.mutate { data in data.terminals.append(prepared) }
        return prepared.id
    }

    // MARK: Terminal → SDK

    private func terminalToSDK(_ session: Session, conversationID: String) async throws -> RuntimeSwitchResult {
        guard let runtime = owner.agentRuntime else { throw RuntimeSwitchError.runtimeUnavailable }
        let id = session.id
        // A failed start puts the session back as it ran: nil means the
        // terminal's own mode logic (the global auto toggle) still applies.
        let modeBefore = session.agentPermissionMode
        // What runs in the agent panes, read before the windows close. A
        // Manager's agent pane is the terminal whose command is the agent.
        let watched = try await agentProcesses(session)
        if session.isManager {
            owner.manager.closeManagerAgentTerminal(id, destroy: ports.destroyTerminal)
        } else {
            owner.tearDownManagedAgentTerminals(id, destroy: ports.destroyTerminal)
        }
        await waitForExit(watched, session: id)

        guard let idx = appState.sessions.firstIndex(where: { $0.id == id }) else {
            throw RuntimeSwitchError.sessionNotFound
        }
        appState.sessions[idx].agentRuntime = .sdk
        appState.sessions[idx].resumeByID = true
        appState.sessions[idx].updatedAt = ports.now()
        persistRuntime(appState.sessions[idx])
        appState.resetHookStateForAgentRelaunch(sessionID: id)

        do {
            // Resumes by the session's conversation id, never `continue`.
            _ = try await runtime.start(session: id)
        } catch {
            let why = error.localizedDescription
            CrowLog.info("[RuntimeSwitch] session \(id.uuidString): the SDK runtime didn't start (\(why)); back to the terminal")
            // A Codex thread a terminal Codex can't take back (Codex archived
            // it, and the runner failed before it unarchived it) gets no
            // terminal, which would start another thread (crow#1874). A
            // Manager gets its terminal anyway, and the error says so.
            let refusal = self.session(id).flatMap { codexTerminalRefusal($0) }
            do {
                try finishOnTerminal(
                    id, openTerminal: refusal == nil || session.isManager, permissionMode: .restore(modeBefore))
            } catch RuntimeSwitchError.terminalUnavailable(_, let terminalWhy) {
                throw RuntimeSwitchError.terminalUnavailable(
                    sessionID: id, why: "The SDK runtime didn't start: \(why) \(terminalWhy)")
            } catch RuntimeSwitchError.reviewCloneUnsafe(let name, let prepWhy) {
                // The review can't go back to its terminal either: it stays
                // on the SDK runtime, stopped, until the clone is fixed.
                throw RuntimeSwitchError.reviewCloneUnsafe(
                    name: name, why: "The SDK runtime didn't start (\(why)), and \(prepWhy)")
            }
            if session.isManager {
                if let refusal, let notice = codexManagerNotice(refusal, for: self.session(id) ?? session) {
                    CrowLog.info("[RuntimeSwitch] session \(id.uuidString): a new conversation: \(refusal.localizedDescription)")
                    throw RuntimeSwitchError.startFailedOnANewConversation(why: why, notice: notice)
                }
            } else if let refusal, let advice = Self.codexTerminalAdvice(refusal, sessionID: id) {
                CrowLog.info("[RuntimeSwitch] session \(id.uuidString): no terminal: \(refusal.localizedDescription)")
                throw RuntimeSwitchError.startFailedWithoutTerminal(why: why, advice: advice)
            }
            throw RuntimeSwitchError.startFailed(why)
        }
        if id == AppState.managerSessionID { appState.managerProcessExited = false }
        return RuntimeSwitchResult(sessionID: id, runtime: .sdk, conversationID: conversationID, changed: true)
    }

    /// Every process in the session's managed agent panes (each pane's shell
    /// and its descendants), with start times. Fails closed, as the
    /// supervisor's live-terminal check does: if tmux can't list the panes,
    /// or can't give the pid of a pane that has a window, the switch is
    /// refused before anything is torn down. A managed terminal with no
    /// window has nothing running in it.
    private func agentProcesses(_ session: Session) async throws -> [(pid: Int32, started: UInt64)] {
        let managed = appState.terminals(for: session.id).filter { $0.isAgentSurface(session: session) }
        guard !managed.isEmpty else { return [] }
        var commands = ports.paneCommands()
        if commands == nil {
            await ports.sleep(timing.retry)
            commands = ports.paneCommands()
        }
        guard let commands else { throw RuntimeSwitchError.terminalUnreadable(name: session.name) }
        var watched: [(pid: Int32, started: UInt64)] = []
        for terminal in managed where commands[terminal.id] != nil {
            var pane = ports.panePID(terminal)
            if pane == nil {
                await ports.sleep(timing.retry)
                pane = ports.panePID(terminal)
            }
            guard let pane else { throw RuntimeSwitchError.terminalUnreadable(name: session.name) }
            for pid in [pane] + ports.processes.descendants(of: pane) {
                if let started = ports.processes.startTime(pid) { watched.append((pid, started)) }
            }
        }
        return watched
    }

    /// Wait for the processes that ran in the closed panes to exit, up to
    /// `exitWait`, then SIGKILL what is left and wait for it to go. Processes
    /// are matched by pid and start time, so a reused pid is never signalled.
    private func waitForExit(_ watched: [(pid: Int32, started: UInt64)], session: UUID) async {
        let processes = ports.processes
        let alive = { (p: (pid: Int32, started: UInt64)) in processes.startTime(p.pid) == p.started }
        let deadline = ports.now().addingTimeInterval(timing.exitWait)
        while watched.contains(where: alive), ports.now() < deadline {
            await ports.sleep(timing.poll)
        }
        let left = watched.filter(alive)
        guard !left.isEmpty else { return }
        CrowLog.info("[RuntimeSwitch] session \(session.uuidString): \(left.count) process(es) outlived the terminal; "
            + "killing \(left.map { String($0.pid) }.joined(separator: ","))")
        for p in left { processes.kill(p.pid, signal: SIGKILL) }
        let killed = ports.now().addingTimeInterval(timing.killWait)
        while left.contains(where: alive), ports.now() < killed {
            await ports.sleep(timing.poll)
        }
    }

    // MARK: - Other paths onto the terminal

    /// `handoff-agent` on an SDK session: stop the runner (interrupting a
    /// running turn, as a handoff ends a terminal agent mid-turn) and move
    /// the session to the terminal runtime. The handoff opens the terminal.
    func leaveSDKForHandoff(sessionID: UUID) async throws {
        guard let session = session(sessionID), session.agentRuntime == .sdk else { return }
        guard let runtime = owner.agentRuntime else { throw RuntimeSwitchError.runtimeUnavailable }
        guard switching.insert(sessionID).inserted else { throw RuntimeSwitchError.inProgress(name: session.name) }
        defer { switching.remove(sessionID) }
        // A review's clone is made safe while its runner still runs, so a
        // clone that can't be refuses the handoff with nothing stopped.
        try prepareReviewForTerminal(session)
        let busy = await sdkBusy(sessionID)
        try await stopSDK(sessionID, runtime: runtime, interrupt: busy != nil)
        try finishOnTerminal(sessionID, openTerminal: false, keepConversation: true)
        CrowLog.info("[CrowTelemetry runtime:switch] session=\(sessionID.uuidString) to=terminal reason=handoff")
    }

    /// The SDK runner's crash-loop fallback (crow#1618). The supervisor has
    /// stopped the runner; this brings the session back in tmux on its own,
    /// resuming the same conversation. A completed or archived session only
    /// moves runtime: nothing runs it on either. A Manager gets its agent
    /// terminal back, so the primary Manager is never left unusable
    /// (crow#1634).
    ///
    /// Returns what the operator's notice says in place of "moved back to the
    /// terminal runtime, where it resumes the same conversation", nil when
    /// that is what happened: a review whose clone can't be made safe for a
    /// terminal agent stays on the SDK runtime (crow#1635), and a Codex thread
    /// a terminal Codex can't take back moves without a terminal (crow#1874).
    /// A Codex Manager's still gets its terminal (``codexTerminalRefusal(_:)``),
    /// and its own folder holds no other session's thread; when that terminal
    /// doesn't resume the conversation either, the notice says so
    /// (``codexManagerNotice(_:for:)``).
    ///
    /// An OpenCode session stays on the SDK runtime, stopped (crow#2037): no
    /// terminal can resume its conversation, and nothing would bring it back
    /// from one (``switchableAgents``). A review stays whether or not it has a
    /// conversation: a terminal OpenCode would load the pull request's own
    /// config (crow#2039). A message starts its runner again; Crow itself
    /// doesn't (``Session/isAgentCrashStopped``). Only a Manager with no
    /// conversation yet (a new one, or a primary whose agent just changed to
    /// OpenCode) goes to a terminal, since it has nothing to lose there.
    ///
    /// A Grok Build (crow#2042) or Antigravity (crow#2044) work session stays as
    /// well: its terminal starts a new conversation, and it doesn't switch back.
    @discardableResult
    func fallBackToTerminal(sessionID: UUID) -> String? {
        guard let session = session(sessionID) else { return nil }
        let freshOpencodeManager = session.agentKind == .openCode && Self.opencodeManagerMayLeave(session)
        if session.agentKind == .openCode, !freshOpencodeManager {
            CrowLog.info("[RuntimeSwitch] session \(sessionID.uuidString): fallback skipped, a terminal OpenCode can't resume it")
            return "A terminal OpenCode can't resume this conversation, which is in Crow's own OpenCode database, so "
                + "the session stays on the SDK runtime, stopped. Send it a message to start it again."
        }
        if let agent = Self.staysAfterCrashes(session) {
            CrowLog.info("[RuntimeSwitch] session \(sessionID.uuidString): fallback skipped, a terminal \(agent) wouldn't resume it")
            return "Crow can't continue \(agent == "Antigravity" ? "an" : "a") \(agent) conversation in a terminal yet, so the session stays on the SDK "
                + "runtime, stopped. Send it a message to start it again."
        }
        let open = Self.switchableKinds.contains(session.kind) && !Self.isClosed(session)
        let refusal = open ? codexTerminalRefusal(session) : nil
        do {
            let terminal = try finishOnTerminal(
                sessionID, openTerminal: open && (refusal == nil || session.isManager))
            CrowLog.info("[CrowTelemetry runtime:switch] session=\(sessionID.uuidString) to=terminal reason=fallback "
                + "terminal=\(terminal?.uuidString ?? "-")")
            if freshOpencodeManager {
                return "Crow moved this Manager to the terminal runtime, where its OpenCode starts a new conversation."
            }
            if session.isManager {
                if let notice = codexManagerNotice(refusal, for: session) {
                    return "Crow moved this Manager to the terminal runtime, but \(notice)"
                }
            } else if let refusal, let advice = Self.codexTerminalAdvice(refusal, sessionID: sessionID) {
                return "Crow moved this session to the terminal runtime without opening a terminal: \(advice)"
            }
        } catch RuntimeSwitchError.reviewCloneUnsafe(_, let why) {
            CrowLog.info("[RuntimeSwitch] session \(sessionID.uuidString): fallback refused, the review clone isn't safe: \(why)")
            return "Crow couldn't make this review's clone safe for a terminal agent (\(why)), so the review stays on "
                + "the SDK runtime, stopped. Fix the clone, then send the review a message or run "
                + "crow set-runtime --session \(sessionID.uuidString) terminal."
        } catch {
            CrowLog.info("[RuntimeSwitch] session \(sessionID.uuidString): fallback to the terminal: \(error.localizedDescription)")
        }
        return nil
    }

    /// Whether an OpenCode session may go to a terminal when its runner can't
    /// run (crow#2039): only a Manager with no conversation. Any other would
    /// lose the one it has, or for a review, load the pull request's config.
    nonisolated static func opencodeManagerMayLeave(_ session: Session) -> Bool {
        session.isManager && (session.harnessConversationID ?? "").isEmpty
    }

    // MARK: - Flag off

    /// While the global SDK runtime flag is off, move every SDK session back
    /// to the terminal at its next idle moment: now when no run is active and
    /// no request is pending, otherwise on a later runner status change. Run
    /// at crowd start and on every config reload.
    func reconcileSDKRuntimeFlag() async {
        guard !ports.sdkRuntimeEnabled() else {
            waitingForIdle.removeAll()
            reportedProblems.removeAll()
            return
        }
        for id in appState.sessions.filter({ $0.agentRuntime == .sdk }).map(\.id) {
            await flipBackIfIdle(id)
        }
    }

    /// A runner's status changed: a session the reconciler waits on may be idle now.
    func runnerStatusChanged(sessionID: UUID) async {
        guard waitingForIdle.contains(sessionID) else { return }
        guard !ports.sdkRuntimeEnabled() else {
            waitingForIdle.removeAll()
            return
        }
        await flipBackIfIdle(sessionID)
    }

    private func flipBackIfIdle(_ id: UUID) async {
        guard let session = session(id), session.agentRuntime == .sdk else {
            waitingForIdle.remove(id)
            return
        }
        // Nothing runs a closed session on either runtime: move it, open nothing.
        if Self.isClosed(session) {
            waitingForIdle.remove(id)
            await moveToTerminalStopped(id)
            return
        }
        // A switch in flight finishes first; the next status change retries.
        guard !switching.contains(id) else {
            waitingForIdle.insert(id)
            return
        }
        if await sdkBusy(id) != nil {
            waitingForIdle.insert(id)
            return
        }
        waitingForIdle.remove(id)
        do {
            _ = try await setRuntime(sessionID: id, to: .terminal, force: false)
            reportedProblems.remove(id)
            CrowLog.info("[RuntimeSwitch] session \(id.uuidString): the SDK runtime flag is off; moved to the terminal")
        } catch RuntimeSwitchError.midTurn {
            // A turn started in between.
            waitingForIdle.insert(id)
        } catch RuntimeSwitchError.inProgress {
            waitingForIdle.insert(id)
        } catch RuntimeSwitchError.terminalUnavailable(_, let why) {
            CrowLog.info("[RuntimeSwitch] session \(id.uuidString): on the terminal runtime with no terminal: \(why)")
            report(id, "The SDK runtime is off, so Crow moved this session to the terminal runtime, but it couldn't "
                + "open a terminal: \(why) Run crow relaunch-agent --session \(id.uuidString) to start its agent.")
        } catch RuntimeSwitchError.stopFailed(let why) {
            stopFailed(id, why)
        } catch RuntimeSwitchError.reviewCloneUnsafe(_, let why) {
            keepUnsafeReviewOnSDK(id, why)
        } catch {
            // Nothing to resume (no conversation, no transcript, a harness or
            // kind that doesn't switch, a Codex thread a terminal Codex can't
            // resume): stop what runs and put it on the terminal runtime
            // without a terminal, or a Manager with its terminal. `crow
            // relaunch-agent` starts one. A Codex thread a terminal would
            // replace with another (crow#1874) is the operator's to bring
            // back, so they hear why and what to run; a Codex Manager's
            // operator hears when its terminal doesn't continue it. An
            // OpenCode session's operator hears that no terminal can
            // (crow#2037), and a Grok Build or Antigravity one's that Crow
            // can't yet (crow#2042, crow#2044).
            CrowLog.info("[RuntimeSwitch] session \(id.uuidString): the SDK runtime flag is off and "
                + "\(error.localizedDescription) Moving it to the terminal runtime, stopped.")
            // Read before the move, which sets a Manager's aside.
            let conversation = session.harnessConversationID
            await moveToTerminalStopped(id)
            if let refusal = error as? RuntimeSwitchError, let moved = self.session(id),
               let notice = flagOffCodexNotice(refusal, session: moved)
                ?? Self.flagOffOpencodeNotice(moved, conversation: conversation)
                ?? Self.flagOffStayingNotice(moved, conversation: conversation) {
                report(id, notice)
            }
        }
    }

    /// What the operator hears when the SDK runtime flag is off and a Codex
    /// session moves to the terminal runtime, because a terminal Codex can't
    /// resume its thread (crow#1874): a work session or a review moves
    /// without a terminal, and hears why and what to run to get it going
    /// again; a Manager gets its terminal (`moveToTerminalStopped`), and hears
    /// that it doesn't continue the conversation when it doesn't
    /// (``codexManagerNotice(_:for:)``). Nil for any other refusal.
    func flagOffCodexNotice(_ error: RuntimeSwitchError, session: Session) -> String? {
        if session.isManager {
            return codexManagerNotice(error, for: session).map {
                "The SDK runtime is off, so Crow moved this Manager to the terminal runtime, but \($0)"
            }
        }
        return Self.codexTerminalAdvice(error, sessionID: session.id).map {
            "The SDK runtime is off, so Crow moved this session to the terminal runtime without opening a terminal: \($0)"
        }
    }

    /// What the operator hears when the SDK runtime flag is off and an open
    /// OpenCode session moved to the terminal runtime (crow#2037): its
    /// `conversation` didn't come along, and what to do now. A Manager got its
    /// terminal, on a new conversation; a review isn't sent to
    /// `relaunch-agent`, where OpenCode would load the pull request's own
    /// config (crow#2039). Nil for a closed session, which runs nothing
    /// anyway, for a Manager that had no conversation, and for any other
    /// session.
    nonisolated static func flagOffOpencodeNotice(_ session: Session, conversation: String?) -> String? {
        guard session.agentKind == .openCode, session.agentRuntime == .terminal, !isClosed(session) else { return nil }
        let which = conversation.map { " \($0)" } ?? ""
        let why = "its OpenCode conversation\(which) is in Crow's own OpenCode database, which a terminal OpenCode "
            + "doesn't read"
        if session.isManager {
            guard conversation != nil else { return nil }
            return "The SDK runtime is off, so Crow moved this Manager to the terminal runtime, but \(why), so the "
                + "agent in its terminal starts a new conversation."
        }
        let next = switch session.kind {
        case .review:
            "Start the review again to finish it. A terminal OpenCode loads the pull request's own config, which the "
                + "SDK runtime kept out."
        case .job: "Run the job again to start it over."
        default: "Run crow relaunch-agent --session \(session.id.uuidString) to start its agent on a new conversation."
        }
        return "The SDK runtime is off, so Crow moved this session to the terminal runtime without opening a terminal: "
            + "\(why). \(next)"
    }

    /// The agents whose conversation Crow can't continue in a terminal yet
    /// (Grok Build, crow#2042, and Antigravity, crow#2044), by name.
    nonisolated private static func stayingAgentName(_ session: Session) -> String? {
        switch session.agentKind {
        case .grok, .antigravity: CrowAttribution.agentDisplayName(for: session.agentKind)
        default: nil
        }
    }

    /// The agent's name when a crash loop leaves `session` on the SDK runtime
    /// because it runs one of those there. Nil for a kind the SDK runtime
    /// doesn't run on it: the primary Manager's agent can change to Grok Build
    /// while its old runner is busy, and then it gets its terminal.
    nonisolated static func staysAfterCrashes(_ session: Session) -> String? {
        SDKRuntimeSettings.supports(agent: session.agentKind, kind: session.kind) ? stayingAgentName(session) : nil
    }

    /// The same for an open work session on one of those agents, the only kind
    /// the SDK runtime runs on them. Nil for a closed one and any other.
    nonisolated static func flagOffStayingNotice(_ session: Session, conversation: String?) -> String? {
        guard let agent = stayingAgentName(session), session.kind == .work, session.agentRuntime == .terminal,
              !isClosed(session) else { return nil }
        let which = conversation.map { " \($0)" } ?? ""
        return "The SDK runtime is off, so Crow moved this session to the terminal runtime without opening a terminal: "
            + "Crow can't continue its \(agent) conversation\(which) in a terminal yet. "
            + "Run crow relaunch-agent --session \(session.id.uuidString) to start its agent on a new conversation."
    }

    /// What a Codex Manager's notice says once it is on its terminal after
    /// `refusal` (crow#1874), or nil when that terminal resumes the
    /// conversation after all. The Manager's launch has its own rule
    /// (`OpenAICodexAgent.resumableThreadID`, CROW-1409): it resumes by id
    /// whenever the thread's rollout in `sessions` records the provider its
    /// Codex runs under now, whatever folder or source the rollout records.
    /// So a thread refused for its folder or source alone is resumed there
    /// (Codex may ask which folder to continue in) and gets no notice, and
    /// one refused for those whose rollout isn't one the launch resumes is
    /// named for the launch's reason: its provider, or Codex's archive
    /// (review round 9).
    func codexManagerNotice(_ refusal: RuntimeSwitchError?, for session: Session) -> String? {
        guard let refusal else { return nil }
        guard case .codexThreadUnresumable(let name, let conversation, _) = refusal else {
            return Self.codexManagerNotice(refusal)
        }
        let current = ports.codexProvider(owner, session)
        let gateway = Self.codexGateway(of: session)
        if let meta = ports.codexRollout(conversation) {
            guard let recorded = meta.modelProvider else {
                return Self.codexManagerNotice(.codexThreadUnresumable(
                    name: name, conversationID: conversation, why: "its rollout records no model provider"))
            }
            guard recorded != current else { return nil }
            return Self.codexManagerNotice(.codexProviderMismatch(
                name: name, conversationID: conversation, recorded: recorded, current: current, gateway: gateway))
        }
        if let archived = ports.codexArchivedRollout(conversation) {
            let change = archived.modelProvider.flatMap {
                $0 == current ? nil : CodexProviderChange(recorded: $0, current: current, gateway: gateway)
            }
            return Self.codexManagerNotice(.codexThreadArchived(
                name: name, conversationID: conversation, providerChange: change))
        }
        return Self.codexManagerNotice(refusal)
    }

    /// The notice for a Codex Manager on its terminal now, from its thread
    /// as ``codexTerminalRefusal(_:)`` finds it: nil when that terminal
    /// resumes the conversation.
    func codexManagerNotice(for session: Session) -> String? {
        codexManagerNotice(codexTerminalRefusal(session), for: session)
    }

    /// The text of a Codex Manager's notice once it is on a terminal whose
    /// Codex can't resume its thread (crow#1874), after the clause that says
    /// how it got there: which conversation, why, and that the agent in that
    /// terminal doesn't continue it. It names no command: none brings that
    /// conversation back to a Manager's terminal. Nil for any other refusal.
    /// Ask ``codexManagerNotice(_:for:)`` first: a Manager's terminal
    /// resumes some threads `checkSwitch` refuses.
    nonisolated static func codexManagerNotice(_ error: RuntimeSwitchError) -> String? {
        codexTerminalWhy(error).map {
            "a terminal Codex can't resume its conversation \($0.conversation) (\($0.reason)), so the agent in its "
                + "terminal doesn't continue that conversation."
        }
    }

    /// The conversation a terminal Codex can't take back, and why. Nil for
    /// any other refusal.
    nonisolated static func codexTerminalWhy(_ error: RuntimeSwitchError) -> (conversation: String, reason: String)? {
        switch error {
        case .codexProviderMismatch(_, let conversation, let recorded, let current, _):
            return (conversation, "it was recorded under the model provider '\(recorded)', and its Codex runs under "
                + "'\(current)' now")
        case .codexThreadArchived(_, let conversation, nil):
            return (conversation, "Codex has archived it")
        case .codexThreadArchived(_, let conversation, let change?):
            return (conversation, "Codex has archived it, and it was recorded under the model provider "
                + "'\(change.recorded)' while its Codex runs under '\(change.current)' now")
        case .codexThreadUnresumable(_, let conversation, let why):
            return (conversation, why)
        default:
            return nil
        }
    }

    /// Why a terminal Codex can't take a session's thread back, and what to
    /// run (crow#1874), for every path that leaves a work session or a review
    /// on the terminal runtime without a terminal instead. Nil for any other
    /// refusal.
    nonisolated static func codexTerminalAdvice(_ error: RuntimeSwitchError, sessionID id: UUID) -> String? {
        let relaunch = "crow relaunch-agent --session \(id.uuidString)"
        switch error {
        case .codexProviderMismatch(_, let conversation, let recorded, let current, let gateway):
            return "its Codex conversation \(conversation) was recorded under the model provider "
                + "'\(recorded)', and its Codex runs under '\(current)' now, so a terminal Codex would start a new "
                + "conversation. Route \(gateway) for Codex as it was, then run \(relaunch) to resume it."
        case .codexThreadArchived(_, let conversation, nil):
            return "Codex has archived its conversation \(conversation), and a terminal Codex resumes only a "
                + "conversation that isn't. Run codex unarchive \(conversation), then \(relaunch) to resume it."
        case .codexThreadArchived(_, let conversation, let change?):
            return "Codex has archived its conversation \(conversation), and a terminal Codex resumes only a "
                + "conversation that isn't. It was also recorded under the model provider '\(change.recorded)', "
                + "and its Codex runs under '\(change.current)' now. Run codex unarchive \(conversation) and route "
                + "\(change.gateway) for Codex as it was, then run \(relaunch) to resume it."
        case .codexThreadUnresumable(_, let conversation, let why):
            return "a terminal Codex can't resume its conversation \(conversation) (\(why)), so it would start "
                + "a new one. Run \(relaunch) to start its agent on a new conversation."
        default:
            return nil
        }
    }

    private func moveToTerminalStopped(_ id: UUID) async {
        guard switching.insert(id).inserted else { return }
        defer { switching.remove(id) }
        // A review whose clone can't be made safe keeps its runner and stays
        // on the SDK (crow#1635): no path puts it on the terminal runtime
        // unprepared.
        if let session = session(id) {
            do {
                try prepareReviewForTerminal(session)
            } catch {
                keepUnsafeReviewOnSDK(id, Self.reason(error))
                return
            }
        }
        if let runtime = owner.agentRuntime {
            do {
                try await stopSDK(id, runtime: runtime, interrupt: false)
            } catch {
                let why = (error as? RuntimeSwitchError).map {
                    if case .stopFailed(let why) = $0 { return why }
                    return $0.localizedDescription
                } ?? error.localizedDescription
                stopFailed(id, why)
                return
            }
        }
        guard let session = session(id), session.agentRuntime == .sdk else { return }
        do {
            // A Manager is always on: it gets its agent terminal, a fresh one
            // when there is no conversation to resume (crow#1634).
            try finishOnTerminal(id, openTerminal: session.isManager && !Self.isClosed(session))
        } catch RuntimeSwitchError.reviewCloneUnsafe(_, let why) {
            keepUnsafeReviewOnSDK(id, why)
            return
        } catch {
            CrowLog.info("[RuntimeSwitch] session \(id.uuidString): couldn't move it to the terminal runtime: \(error.localizedDescription)")
        }
        reportedProblems.remove(id)
    }

    /// A review's clone can't be made safe for a terminal agent (crow#1635),
    /// so the flag-off move leaves the review on the SDK. Tell the operator
    /// once, and try again on its next status change or config reload.
    private func keepUnsafeReviewOnSDK(_ id: UUID, _ why: String) {
        CrowLog.info("[RuntimeSwitch] session \(id.uuidString): the review clone isn't safe for a terminal agent: \(why)")
        waitingForIdle.insert(id)
        report(id, "The SDK runtime is off, but Crow couldn't make this review's clone safe for a terminal agent: "
            + "\(why) It stays on the SDK runtime; Crow tries again when the runner's state changes or the config "
            + "reloads. Fix the clone, or end the review.")
    }

    /// The detail of a review prep failure, without the error's own framing.
    private static func reason(_ error: Error) -> String {
        if case RuntimeSwitchError.reviewCloneUnsafe(_, let why) = error { return why }
        return error.localizedDescription
    }

    /// The runner wouldn't stop, so the session stays on the SDK with the flag
    /// off. Tell the operator, and try again on its next status change.
    private func stopFailed(_ id: UUID, _ why: String) {
        CrowLog.info("[RuntimeSwitch] session \(id.uuidString): the SDK runtime didn't stop: \(why)")
        waitingForIdle.insert(id)
        report(id, "The SDK runtime is off, but Crow couldn't stop this session's SDK runner: \(why) "
            + "It stays on the SDK runtime; Crow tries again when the runner's state changes or the config reloads.")
    }

    /// Tell the operator once that the flag-off move didn't finish, until it
    /// does. The daemon turns it into an `agentRuntimeFallback` notification.
    private func report(_ id: UUID, _ body: String) {
        guard reportedProblems.insert(id).inserted, let session = session(id) else { return }
        owner.onRuntimeSwitchProblem?(session, body)
    }

    // MARK: - Helpers

    private func session(_ id: UUID) -> Session? {
        appState.sessions.first { $0.id == id }
    }

    nonisolated private static func isClosed(_ session: Session) -> Bool {
        session.status == .completed || session.status == .archived
    }

    private func persistRuntime(_ session: Session) {
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == session.id }) {
                data.sessions[i].agentRuntime = session.agentRuntime
                data.sessions[i].resumeByID = session.resumeByID
                data.sessions[i].agentPermissionMode = session.agentPermissionMode
                data.sessions[i].harnessConversationID = session.harnessConversationID
                data.sessions[i].harnessConversationHistory = session.harnessConversationHistory
                data.sessions[i].updatedAt = session.updatedAt
            }
        }
    }
}

// MARK: - SessionService facades

extension SessionService {
    /// Switch a Claude Code or Codex work session's, review's or Manager's
    /// runtime, keeping its conversation (crow#1624, crow#1874).
    public func setRuntime(sessionID: UUID, to runtime: AgentRuntime, force: Bool = false) async throws -> RuntimeSwitchResult {
        try await runtimeSwitch.setRuntime(sessionID: sessionID, to: runtime, force: force)
    }

    /// The SDK runner's crash-loop fallback hands the session to the terminal.
    /// Returns what the operator's notice says when the session didn't simply
    /// resume its conversation in a terminal, nil when it did: why a review
    /// stayed on the SDK runtime, why a Codex session moved without a
    /// terminal and what to run, or that a Codex Manager's terminal doesn't
    /// continue its conversation (``RuntimeSwitchController/fallBackToTerminal(sessionID:)``).
    @discardableResult
    public func fallBackToTerminalRuntime(sessionID: UUID) -> String? {
        runtimeSwitch.fallBackToTerminal(sessionID: sessionID)
    }

    /// Move SDK sessions back to the terminal while the global flag is off.
    public func reconcileSDKRuntimeFlag() async {
        await runtimeSwitch.reconcileSDKRuntimeFlag()
    }

    /// A runner's status changed: the flag-off reconciler's retry, and the
    /// SDK primary Manager's exited flag (crow#1634).
    public func agentRunnerStatusChanged(sessionID: UUID) async {
        manager.sdkRunnerStatusChanged(sessionID)
        await runtimeSwitch.runnerStatusChanged(sessionID: sessionID)
    }

    /// An SDK session's turn ended (crow#1631): its message queue sends the
    /// next message, or holds after a turn that didn't complete.
    public func agentTurnEnded(sessionID: UUID, status: String) async {
        await agentQueue?.turnEnded(sessionID: sessionID, status: status)
    }
}

public extension Session {
    /// Whether `set-runtime` moves a session of this kind and harness between
    /// the terminal and the SDK runtime (`RuntimeSwitchController`'s
    /// `switchableKinds` and `switchableAgents`). The flag, the session's
    /// status and its conversation are checked when it switches.
    var runtimeSwitchable: Bool {
        RuntimeSwitchController.switchableKinds.contains(kind)
            && RuntimeSwitchController.switchableAgents.contains(agentKind)
    }
}
