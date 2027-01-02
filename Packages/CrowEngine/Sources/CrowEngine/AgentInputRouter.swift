import CrowCore
import CrowIPC
import Foundation

// One input route per session (crow#1623).
//
// Every write to a session's agent used to end in a `SessionTerminal` and
// tmux keystrokes. An SDK session (`agent_runtime: sdk`) has no agent
// terminal: its agent runs in a detached runner that crowd drives through
// `AgentRuntimeControl` (#1618). `AgentInputRouter` sits above
// `TerminalRouter`, which stays the tmux facade, and picks the way in by the
// session's runtime: a terminal session gets its managed terminal exactly as
// before, and an SDK session gets the runtime's send, respond and interrupt.

/// Where crowd reads an SDK session's open requests: #1619's projection of
/// the session's runtime events. Its tasks too (crow#1697), so a task stop
/// is checked against what the session runs.
public protocol AgentRuntimeRequestSource: Sendable {
    /// The session's pending requests, the one its status row names first.
    func pendingRequests(session: UUID) async throws -> [AgentRuntimeRequest]
    /// The session's tasks, oldest first: the running ones, and with
    /// `includeEnded` the ended ones the store still keeps.
    func tasks(session: UUID, includeEnded: Bool) async throws -> [AgentRuntimeTask]
}

/// How a message sent while the agent is working is treated. With no turn
/// running, both start one.
public enum AgentInputMode: String, Sendable, CaseIterable {
    /// Put the message into the running turn now. The default for what the
    /// operator (or an MCP client) sends.
    case steer
    /// Hold it until the running turn ends, then run it as the next turn.
    /// Crow's own prompts (CI, reviews, conflicts, quick actions, held
    /// prompts, the merge notice) always go this way.
    case queue

    var runtimeMode: AgentRuntimeSendMode {
        switch self {
        case .steer: .steer
        case .queue: .queue
        }
    }
}

/// Who is writing to the agent, for the log line and the session's attention
/// record (crow#1812).
public enum AgentInputOrigin: String, Sendable, CaseIterable {
    /// `crow send` from a shell that isn't a Crow session's, the web composer.
    case operatorSend = "operator"
    /// `crow send` from another Crow session: the CLI passes `from_session`
    /// when `$CROW_SESSION_ID` is set, as when a Manager drives a coder
    /// (crow#1812). It goes in as the operator's own send does; only the
    /// attention record tells the two apart.
    case session
    /// An MCP client (`send_prompt`, `answer_question`, …).
    case mcp
    /// An auto-respond prompt (CI, a review).
    case autoRespond = "auto_respond"
    /// A session-card quick action.
    case quickAction = "quick_action"
    /// A prompt auto-respond held and released.
    case heldPrompt = "held_prompt"
    /// A Crow notice to a running agent: after a direct merge, or after a
    /// child took over one of the session's worktrees (crow#1833).
    case mergeNotice = "merge_notice"
    /// A scheduled job's prompt, one turn each (crow#1633).
    case scheduledJob = "job"
    /// A Scratch item sent to a Manager (`todo talk`, `explore`).
    case scratch
    /// A child notice to a parent session (crow#1831): one of its children's
    /// runs ended, its PR merged or closed, or it opened a question or an
    /// approval.
    case childNotice = "child_notice"
    /// The one message a session waiting on an AWS sign-in gets once the
    /// profile is signed in to the expected account (crow#2014).
    case awsSignIn = "aws_sign_in"
    /// What the operator did on a release's card, or how its tag ended, for
    /// the release's session (crow#2018).
    case releaseCard = "release_card"

    /// Whether a message from here starts an SDK session's stopped runner
    /// before it goes (crow#1685). Only the operator's own messages do, as a
    /// terminal session's agent stays open to them after it completes: the
    /// runner of a completed session is stopped once it is idle, and the
    /// next message brings it back on the same conversation. Crow's own
    /// prompts wait for a runner instead (``AgentInputHold/runnerDetached``),
    /// and the paths that start one themselves (Managers, job runs, reviews,
    /// restart recovery) do so before they deliver.
    ///
    /// A parked session (``Session/isAgentParked``, crow#1818) is the
    /// exception: every origin starts its runner, since crowd stopped it only
    /// to free memory and nothing else would ever bring it back.
    ///
    /// A child notice (crow#1831) starts one too: the parent asked for its
    /// children's news by starting them, and a notice that waited for a
    /// runner would wait until someone typed into the parent. So does the
    /// AWS sign-in message (crow#2014): the session asked for it. And what the
    /// operator approved on a release's card (crow#2018): the session waits
    /// for it.
    ///
    /// None of Crow's own starts a session the crash limit stopped
    /// (``Session/isAgentCrashStopped``, crow#2037):
    /// ``mayStartRunner(of:)`` is what decides.
    public var startsStoppedRunner: Bool {
        self == .operatorSend || self == .session || self == .childNotice || self == .awsSignIn || self == .releaseCard
    }

    /// Whether a message from here may start `session`'s runner when none
    /// runs. One the crash limit stopped waits, as after a Stop, for a message
    /// that ends one (``endsStop``).
    public func mayStartRunner(of session: Session) -> Bool {
        (startsStoppedRunner || session.isAgentParked) && (endsStop || !session.isAgentCrashStopped)
    }

    /// Whether a message from here ends a Stop (``AppState/agentStoppedAt``,
    /// crow#1831): one from the operator, another session or MCP. Crow's
    /// own prompts don't, so a child notice waits for one of those.
    public var endsStop: Bool { self == .operatorSend || self == .session || self == .mcp }

    /// How the session's attention record counts an input from here
    /// (crow#1812): the operator's own and an MCP client's are touches,
    /// another session's is tallied apart, Crow's own prompts are not counted.
    /// A quick action counts where the operator clicks it (`quick-action`),
    /// not here: Crow's own auto-rebase and CI-queue dispatches send it too.
    public var attentionSource: AttentionSource {
        switch self {
        case .operatorSend: .operator
        case .mcp: .mcp
        case .session: .session
        case .autoRespond, .quickAction, .heldPrompt, .mergeNotice, .scheduledJob, .scratch,
             .childNotice, .awsSignIn, .releaseCard:
            .automation
        }
    }
}

/// The way into a session's agent right now.
public enum AgentInputRoute: Sendable {
    /// The session's managed terminal, typed into through `TerminalRouter`.
    case terminal(SessionTerminal)
    /// The session's SDK runtime (`agent_runtime: sdk`).
    case runtime
    /// Neither: why, for the operator.
    case unavailable(String)

    public var isRuntime: Bool {
        if case .runtime = self { return true }
        return false
    }
}

/// Why a prompt Crow generates can't go to an SDK session yet. Each clears
/// on its own: the runner attaches, the request is answered, the limit resets.
public enum AgentInputHold: String, Sendable, Equatable {
    /// No runner is connected to serve the session.
    case runnerDetached
    /// The agent waits on an approval or a question.
    case requestPending
    /// The agent is at its usage limit.
    case usageLimit
}

/// A write the route refused, or that didn't arrive. The message is the
/// operator's: the RPCs pass it through as is.
public enum AgentInputError: Error, LocalizedError, Equatable {
    case sessionNotFound
    /// There is no way into the session's agent.
    case noRoute(String)
    /// The verb is for SDK sessions; this one runs in a terminal.
    case terminalSession(name: String, verb: String)
    /// The runner isn't connected.
    case runnerDetached(name: String)
    /// The session is archived: nothing runs its SDK agent (crow#1685).
    case sessionArchived(name: String, id: UUID)
    /// The runner was stopped, and starting it again for this message failed.
    case runnerNotStarted(name: String, why: String)
    /// An approval or question is open: answer it first.
    case requestPending(name: String, requestIDs: [String])
    /// The session has no task by that id (crow#1697).
    case taskNotFound(name: String, taskID: String)
    /// The task has already ended (crow#1697).
    case taskNotRunning(taskID: String, status: String)
    /// Nothing left to send once the trailing newline is dropped.
    case emptyMessage
    /// No request store in this process.
    case requestsUnavailable
    /// The tmux paste failed, or the runtime's answer never came (a late
    /// ack, a dropped connection): the runner may have applied it.
    case notDelivered(String)
    /// The runner answered the message with an error: it wasn't applied.
    /// The runner keeps that answer for the command id, so a retry needs a
    /// new one.
    case runtimeRefused(String)
    /// A decision the runtime can't carry out (`accept_always`, or one this
    /// build doesn't know).
    case unsupportedDecision(String)

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound:
            "Session not found"
        case .noRoute(let why):
            why
        case .terminalSession(let name, let verb):
            "Session \(name) runs its agent in a terminal, not on the SDK runtime; \(verb) works on SDK sessions only."
        case .runnerDetached(let name):
            "Session \(name)'s SDK runner isn't attached, so its agent can't take input now. Try again once it is running."
        case .sessionArchived(let name, let id):
            Self.archivedMessage(name: name, id: id)
        case .runnerNotStarted(let name, let why):
            "Session \(name)'s SDK runner isn't running, and Crow couldn't start it for this message: \(why)"
        case .requestPending(let name, let ids):
            "Session \(name)'s agent is waiting on "
                + (ids.count == 1 ? "request \(ids[0])" : "requests \(ids.joined(separator: ", "))")
                + ". Answer it first: crow approve for an approval, crow answer-question for a question, "
                + "or stop the turn with crow interrupt."
        case .taskNotFound(let name, let taskID):
            "Session \(name) has no task \(taskID). Its tasks are the task.updated events in crow agent-events."
        case .taskNotRunning(let taskID, let status):
            "Task \(taskID) isn't running: it ended (\(status))."
        case .emptyMessage:
            "There is nothing to send: the message is empty."
        case .requestsUnavailable:
            "Crow can't read this session's requests: its SDK event store isn't open."
        case .notDelivered(let why), .runtimeRefused(let why):
            why
        case .unsupportedDecision(let raw):
            "decision must be one of \(AgentRequestDecision.runtimeDecisions.map(\.rawValue).joined(separator: ", ")), "
                + "not \(raw)."
        }
    }

    /// Why an archived SDK session's agent takes no message, and how to get
    /// it back. crowd's supervisor refuses a start with the same words.
    public static func archivedMessage(name: String, id: UUID) -> String {
        "Session \(name) is archived, so its agent can't take messages. To talk to it again, move it back to "
            + "active: crow set-status --session \(id.uuidString) active."
    }
}

/// What `deliver` did.
public struct AgentInputReceipt: Sendable, Equatable {
    /// `terminal` or `sdk`.
    public var route: String
    /// For an SDK session, the mode the message went in.
    public var mode: AgentInputMode?
    /// For an SDK session, the message's command id (also its id in the
    /// conversation).
    public var commandID: UUID?

    public var json: [String: JSONValue] {
        var o: [String: JSONValue] = ["route": .string(route)]
        if let mode { o["mode"] = .string(mode.rawValue) }
        if let commandID { o["command_id"] = .string(commandID.uuidString.lowercased()) }
        return o
    }
}

/// What `interrupt` did.
public enum AgentInterruptOutcome: String, Sendable, Equatable {
    /// No turn was running (or no runner): nothing to do.
    case idle
    /// The runtime was asked to stop the turn; it escalates on its own.
    case interruptRequested = "interrupt_requested"
    /// The agent's process group was killed. The runner stays.
    case forceStopped = "force_stopped"
}

/// The session-keyed route every input path goes through.
///
/// It holds no routing state of its own, so the engine's RPCs and
/// auto-respond can each build one over the same `AppState` and runtime. The
/// one thing it remembers is the answers it gave by command id
/// (``answerOnce(commandID:sessionID:_:)``), for the RPCs that share it.
@MainActor
public final class AgentInputRouter {

    /// The tmux leg. A seam for tests, which have no tmux server.
    public struct TerminalIO: Sendable {
        public var canSend: @MainActor (SessionTerminal) -> Bool
        public var deliver: @MainActor (SessionTerminal, String) throws -> Void
        /// The pane's live foreground command, nil when tmux can't say.
        public var paneCommand: @MainActor (SessionTerminal) -> String?

        public init(
            canSend: @escaping @MainActor (SessionTerminal) -> Bool,
            deliver: @escaping @MainActor (SessionTerminal, String) throws -> Void,
            paneCommand: @escaping @MainActor (SessionTerminal) -> String? = { _ in nil }
        ) {
            self.canSend = canSend
            self.deliver = deliver
            self.paneCommand = paneCommand
        }

        public static let live = TerminalIO(
            canSend: { TerminalRouter.canSend($0) },
            deliver: { try TerminalRouter.deliver($0, text: $1) },
            paneCommand: { TerminalRouter.paneCurrentCommand($0) })
    }

    public let appState: AppState
    public let runtime: (any AgentRuntimeControl)?
    public let requests: (any AgentRuntimeRequestSource)?
    public let terminal: TerminalIO
    /// Where the inputs that reach an SDK session's agent are counted
    /// (crow#1812): each message, answer, approval and stop, by origin. Nil
    /// counts nothing (the app, and the routers that only carry Crow's own
    /// prompts).
    public var attention: SessionAttentionRecorder?
    /// Where the operator's own messages wake a snoozed session (crow#1828).
    /// Nil wakes nothing (the app, and the routers that only carry Crow's
    /// own prompts).
    public var snooze: SessionSnoozeController?
    private let newCommandID: @Sendable () -> UUID
    private let now: @Sendable () -> Date

    public init(
        appState: AppState,
        runtime: (any AgentRuntimeControl)?,
        requests: (any AgentRuntimeRequestSource)? = nil,
        terminal: TerminalIO = .live,
        attention: SessionAttentionRecorder? = nil,
        snooze: SessionSnoozeController? = nil,
        newCommandID: @escaping @Sendable () -> UUID = { UUID() },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.appState = appState
        self.runtime = runtime
        self.requests = requests
        self.terminal = terminal
        self.attention = attention
        self.snooze = snooze
        self.newCommandID = newCommandID
        self.now = now
    }

    // MARK: - Route

    func session(_ id: UUID) -> Session? {
        appState.sessions.first(where: { $0.id == id })
    }

    /// Whether the session runs its agent on the SDK runtime.
    public func isRuntimeSession(_ id: UUID) -> Bool {
        session(id)?.agentRuntime == .sdk
    }

    /// The way into the session's agent now.
    public func route(for sessionID: UUID) -> AgentInputRoute {
        guard let session = session(sessionID) else { return .unavailable("Session not found") }
        if session.agentRuntime == .sdk {
            // No supervisor: the app's own router and tests. There is no
            // terminal to fall back to either: the agent isn't in one.
            guard runtime != nil else {
                return .unavailable("Session \(session.name) runs on the SDK runtime, which this Crow process doesn't run.")
            }
            return .runtime
        }
        guard let managed = appState.terminals(for: sessionID).first(where: { $0.isManaged }) else {
            return .unavailable("Session \(session.name) has no managed agent terminal.")
        }
        return .terminal(managed)
    }

    /// The runner's latest state, stopped when there is none.
    public func runnerInfo(_ sessionID: UUID) -> AgentRunnerInfo {
        runtime?.runnerInfo(session: sessionID) ?? .stopped
    }

    /// Whether a runner is connected and serving the session.
    public func runnerAttached(_ sessionID: UUID) -> Bool {
        let info = runnerInfo(sessionID)
        return info.state == .running && info.connected
    }

    /// Whether crowd parked the session's idle runner (crow#1818) and none
    /// runs now: ``deliver`` starts a new one on the same conversation for
    /// any origin, so Crow's prompts go instead of waiting for a runner.
    public func isParked(_ sessionID: UUID) -> Bool {
        guard session(sessionID)?.isAgentParked == true else { return false }
        let info = runnerInfo(sessionID)
        return Self.restartable(info.state) || Self.startingForTyping(info)
    }

    /// The operator began to type and the runner is on its way up. Input
    /// doesn't wait for a state change: `start` returns it once it runs.
    nonisolated static func startingForTyping(_ info: AgentRunnerInfo) -> Bool {
        info.state == .starting && info.warmed
    }

    /// Whether the route can take text now: the terminal's window is bound,
    /// or the runner is attached.
    public func canDeliver(sessionID: UUID) -> Bool {
        switch route(for: sessionID) {
        case .terminal(let managed): terminal.canSend(managed)
        case .runtime: runnerAttached(sessionID)
        case .unavailable: false
        }
    }

    /// The usage limit an SDK session's runner reported, while it lasts
    /// (``AgentRunnerInfo/usageLimitInForce(at:)``).
    public func runtimeUsageLimit(sessionID: UUID) -> AgentUsageLimit? {
        runnerInfo(sessionID).usageLimitInForce(at: now())
    }

    /// Why a prompt Crow generates must wait before it goes to this SDK
    /// session, nil when it can go now: the runner isn't attached, it holds
    /// an approval or question, or its usage limit is in force. All three
    /// read the runner's own board. Terminal sessions have their own holds
    /// (the usage limit and an exited agent), checked against the pane.
    /// A parked session's prompt goes now: its delivery starts the runner.
    public func runtimeHold(sessionID: UUID) -> AgentInputHold? {
        let info = runnerInfo(sessionID)
        guard info.state == .running, info.connected else {
            return isParked(sessionID) ? nil : .runnerDetached
        }
        if !info.pendingRequests.isEmpty { return .requestPending }
        if info.usageLimitInForce(at: now()) != nil { return .usageLimit }
        return nil
    }

    // MARK: - Deliver

    /// Text written for a terminal as one SDK user message: a single trailing
    /// newline (the Enter a terminal send ends with) is dropped, and inner
    /// newlines stay in the message. Nil when nothing is left.
    public nonisolated static func runtimeMessage(_ text: String) -> String? {
        var message = text
        // `\r\n` is one Character, so this drops it whole.
        if message.last.map({ $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) == true {
            message.removeLast()
        }
        return message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : message
    }

    /// Send text to the session's agent.
    ///
    /// A terminal session gets it typed into its managed terminal, as it
    /// always did (`mode` means nothing there). An SDK session gets it as one
    /// user message in `mode`, and it counts as delivered once the runtime
    /// accepted it. An SDK session refuses it while its runner isn't
    /// attached and while an approval or question is open, and always once
    /// it is archived. The operator's own message (`origin`
    /// ``AgentInputOrigin/startsStoppedRunner``) first starts a runner that
    /// was stopped, resuming the conversation, whatever the session's status
    /// (crow#1685). So does any origin's message to a parked session
    /// (``Session/isAgentParked``, crow#1818).
    ///
    /// `commandID` names an SDK message: a caller that retries passes the
    /// same id each time, so the runner applies it once. Nil mints one.
    /// `attachments` (SDK sessions only, crow#1631) are uploads the runner
    /// reads and sends with the message; with them the text may be empty.
    @discardableResult
    public func deliver(
        sessionID: UUID, text: String, mode: AgentInputMode = .steer, origin: AgentInputOrigin,
        commandID: UUID? = nil, attachments: [AgentRuntimeAttachment] = [], fromQueue: Bool = false
    ) async throws -> AgentInputReceipt {
        switch route(for: sessionID) {
        case .unavailable(let why):
            throw AgentInputError.noRoute(why)
        case .terminal where !attachments.isEmpty:
            throw AgentInputError.noRoute("Attachments go to SDK sessions only; a terminal session gets file paths typed in.")
        case .terminal(let managed):
            do {
                try terminal.deliver(managed, text)
            } catch {
                throw AgentInputError.notDelivered("The text did not reach the terminal: \(error)")
            }
            CrowLog.info("[AgentInput] \(origin.rawValue) → terminal \(managed.id.uuidString) of session \(sessionID.uuidString) (\(text.count) chars)")
            if !fromQueue { noteOperatorAct(sessionID: sessionID, origin: origin) }
            return AgentInputReceipt(route: "terminal")
        case .runtime:
            let sent = try await sendToRuntime(
                sessionID: sessionID, text: text, mode: mode, origin: origin, commandID: commandID ?? newCommandID(),
                attachments: attachments)
            if !fromQueue { noteOperatorAct(sessionID: sessionID, origin: origin) }
            return AgentInputReceipt(route: "sdk", mode: mode, commandID: sent)
        }
    }

    /// The operator queued a message for the session. That is when they
    /// acted, so a snoozed session wakes now, not when the queue sends it.
    public func noteQueued(sessionID: UUID, origin: AgentInputOrigin) {
        noteOperatorAct(sessionID: sessionID, origin: origin)
    }

    /// Someone wrote to the session's agent. The operator's own message wakes
    /// a snoozed session (crow#1828); another session's send, an MCP
    /// client's and Crow's own prompts don't. A direct send counts as it is
    /// delivered and a queued one as it is queued (``noteQueued``). The
    /// queue's own later send passes `fromQueue` and counts nothing, so a
    /// message queued before a snooze doesn't end it when it goes.
    private func noteOperatorAct(sessionID: UUID, origin: AgentInputOrigin) {
        guard origin == .operatorSend else { return }
        snooze?.noteOperatorMessage(sessionID: sessionID)
    }

    /// The SDK leg of ``deliver``. Returns the message's command id.
    private func sendToRuntime(
        sessionID: UUID, text: String, mode: AgentInputMode, origin: AgentInputOrigin, commandID: UUID,
        attachments: [AgentRuntimeAttachment]
    ) async throws -> UUID {
        guard let runtime, let session = session(sessionID) else { throw AgentInputError.sessionNotFound }
        // Archived: nothing runs its agent, so say so rather than that the
        // runner isn't attached (crow#1685).
        if session.status == .archived {
            throw AgentInputError.sessionArchived(name: session.name, id: sessionID)
        }
        var info = runnerInfo(sessionID)
        if origin.mayStartRunner(of: session), Self.restartable(info.state) || Self.startingForTyping(info) {
            info = try await startStoppedRunner(session, runtime: runtime, origin: origin)
        }
        guard info.state == .running, info.connected else { throw AgentInputError.runnerDetached(name: session.name) }
        guard info.pendingRequests.isEmpty else {
            throw AgentInputError.requestPending(name: session.name, requestIDs: info.pendingRequests)
        }
        let message = Self.runtimeMessage(text) ?? ""
        guard !message.isEmpty || !attachments.isEmpty else { throw AgentInputError.emptyMessage }
        let send: @Sendable () async throws -> Void = {
            try await runtime.send(
                session: sessionID, content: [.text(message)], attachments: attachments, commandID: commandID,
                mode: mode.runtimeMode)
        }
        do {
            do {
                try await send()
            } catch AgentRuntimeError.notRunning
                where self.session(sessionID).map(origin.mayStartRunner(of:)) == true {
                // Stopped between the check and the send: crowd retired an
                // idle completed session's runner, or parked an idle one
                // (crow#1818), just then. The message never reached it, so
                // it goes to the new one under the same id.
                _ = try await startStoppedRunner(session, runtime: runtime, origin: origin)
                try await send()
            }
        } catch let error as AgentInputError {
            throw error
        } catch {
            CrowLog.info("[AgentInput] \(origin.rawValue) → SDK session \(sessionID.uuidString) not accepted: \(error.localizedDescription)")
            let why = "The SDK runtime didn't take the message: \(error.localizedDescription)"
            if case AgentRuntimeError.runnerFailed = error { throw AgentInputError.runtimeRefused(why) }
            throw AgentInputError.notDelivered(why)
        }
        CrowLog.info("[AgentInput] \(origin.rawValue) → SDK session \(sessionID.uuidString) accepted (\(mode.rawValue), \(message.count) chars, \(attachments.count) attachment(s), command \(commandID.uuidString.lowercased()))")
        if origin.endsStop { appState.agentStoppedAt[sessionID] = nil }
        attention?.noteInput(
            sessionID: sessionID, .message(Self.delivery(mode: mode, turnRunning: info.turnState == "running")),
            origin: origin)
        return commandID
    }

    /// How a message went in, for the attention record (crow#1812): one
    /// queued (crowd's queue, or `mode: queue`) is `queue` whether or not a
    /// turn ran when it went; one steered is `steer` into a running turn and
    /// `start` otherwise.
    nonisolated static func delivery(mode: AgentInputMode, turnRunning: Bool) -> AgentMessageDelivery {
        switch mode {
        case .queue: .queue
        case .steer: turnRunning ? .steer : .start
        }
    }

    /// A runner in this state is started again for the operator's message:
    /// none runs, or the one that ran is on its way out (crowd retiring a
    /// completed session's idle runner, or parking one). The supervisor's
    /// `start` waits that one out. A runner starting, reconnecting or being
    /// replaced comes back on its own.
    nonisolated static func restartable(_ state: AgentRunnerState) -> Bool {
        state == .stopped || state == .stopping
    }

    /// Bring back an SDK session's stopped runner for a message the operator
    /// is about to send another way: `crow send --queue`, which `crowd`'s
    /// queue sends only to an attached runner (crow#1685). Nothing happens
    /// when a runner runs, starts or reconnects, or for a terminal session.
    /// Refuses an archived session, as ``deliver`` does.
    public func startRunnerForOperator(sessionID: UUID) async throws {
        guard let runtime, let session = session(sessionID), session.agentRuntime == .sdk else { return }
        if session.status == .archived {
            throw AgentInputError.sessionArchived(name: session.name, id: sessionID)
        }
        guard Self.restartable(runnerInfo(sessionID).state) else { return }
        _ = try await startStoppedRunner(session, runtime: runtime, origin: .operatorSend)
    }

    /// The operator is typing to a parked SDK session
    /// (``Session/agentStartsWhileTyping``): start its agent, so that its
    /// start-up runs while they type and not after they press Send. This is no
    /// message: it wakes no snoozed session, ends no Stop and is no touch in
    /// the attention record. Returns the start, which nobody has to wait for,
    /// or nil when typing starts nothing: any other session, and one at its
    /// usage limit, where the message wouldn't run.
    @discardableResult
    public func operatorIsTyping(sessionID: UUID) throws -> Task<Bool, Never>? {
        guard let runtime, let session = session(sessionID) else { throw AgentInputError.sessionNotFound }
        guard session.agentStartsWhileTyping,
              appState.existingHookState(for: sessionID)?.runtimeStatus?.agentState != .usageLimited else { return nil }
        return Task { await runtime.warm(session: sessionID) }
    }

    /// Start the session's runner for a message (crow#1685): the operator's,
    /// or any origin's to a parked session (crow#1818). It resumes the
    /// session's conversation by id, and the session keeps its status: a
    /// completed session stays completed, as a terminal session does when you
    /// type to its agent. The supervisor clears the park once it runs.
    private func startStoppedRunner(
        _ session: Session, runtime: any AgentRuntimeControl, origin: AgentInputOrigin
    ) async throws -> AgentRunnerInfo {
        let why = session.isAgentParked ? "parked" : "stopped"
        CrowLog.info("[AgentInput] starting the \(why) SDK runner of \(session.status.rawValue) session \(session.id.uuidString) for a message (\(origin.rawValue))")
        let started = ContinuousClock.now
        do {
            let info = try await runtime.start(session: session.id)
            // What a wake costs (crow#1818).
            let elapsed = started.duration(to: .now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            CrowLog.info("[AgentInput] the \(why) SDK runner of session \(session.id.uuidString) started in "
                + String(format: "%.1f", seconds) + "s")
            return info
        } catch {
            CrowLog.info("[AgentInput] SDK session \(session.id.uuidString)'s runner didn't start: \(error.localizedDescription)")
            throw AgentInputError.runnerNotStarted(name: session.name, why: error.localizedDescription)
        }
    }

    // MARK: - Requests

    /// The session's pending requests from the projection, the one its status
    /// row names first.
    public func pendingRequests(sessionID: UUID) async throws -> [AgentRuntimeRequest] {
        guard let requests else { throw AgentInputError.requestsUnavailable }
        return try await requests.pendingRequests(session: sessionID).filter { $0.status == .pending }
    }

    /// Why `request` can't be answered now, nil when it can: it must be
    /// pending, and live, meaning the runner that asked is attached and still
    /// waiting on it. A request the runner no longer holds is answered by
    /// sending a message.
    public func answerRefusal(_ request: AgentRuntimeRequest, sessionID: UUID) -> String? {
        let id = request.requestID
        guard request.status == .pending else {
            return "Request \(id) is \(request.status.rawValue), not pending: there is nothing to answer."
        }
        guard case .live = request.responseCapability else {
            return "Request \(id) can't be answered directly: the runner that asked for it is gone. "
                + "Answer with crow send instead."
        }
        let info = runnerInfo(sessionID)
        guard info.state == .running, info.connected, info.pendingRequests.contains(id) else {
            return "Request \(id) isn't live: the session's runner isn't attached or no longer waits on it. "
                + "Answer with crow send instead."
        }
        return nil
    }

    /// Answer an approval or question of an SDK session. `touch` is what the
    /// attention record counts it as: `.approval` for a decision on an
    /// approval, a form's answers included, `.answer` for a question's
    /// answer. The caller says which, since an approval can carry answers
    /// too (crow#1873 review). `commandID` is the caller's id for this answer
    /// (a browser mints one per click), which the runner applies once; nil
    /// mints one. The decision must be one the runtime carries out
    /// (``AgentRequestDecision/runtimeDecisions``).
    public func respond(
        sessionID: UUID, requestID: String, response: AgentRuntimeResponse, touch: AttentionInput,
        origin: AgentInputOrigin, commandID: String? = nil
    ) async throws {
        guard let session = session(sessionID) else { throw AgentInputError.sessionNotFound }
        guard session.agentRuntime == .sdk else {
            throw AgentInputError.terminalSession(name: session.name, verb: "answering a request")
        }
        guard AgentRequestDecision.runtimeDecisions.contains(response.decision) else {
            throw AgentInputError.unsupportedDecision(response.decision.rawValue)
        }
        guard let runtime else { throw AgentInputError.noRoute("This Crow process doesn't run the SDK runtime.") }
        do {
            try await runtime.respond(
                session: sessionID, requestID: requestID, response: response,
                commandID: commandID ?? newCommandID().uuidString.lowercased())
        } catch {
            throw AgentInputError.notDelivered("The SDK runtime didn't take the answer: \(error.localizedDescription)")
        }
        CrowLog.info("[AgentInput] \(origin.rawValue) answered \(requestID) of SDK session \(sessionID.uuidString): \(response.decision.rawValue)")
        attention?.noteInput(sessionID: sessionID, touch, origin: origin)
    }

    // MARK: - Answers by command id

    /// Answers given (or being given) by `session|command id`, oldest first.
    private var answered: [String: Task<[String: JSONValue], Error>] = [:]
    private var answeredOrder: [String] = []
    /// How many answers are remembered. A browser's repeat comes within
    /// seconds, so a short memory is enough.
    static let rememberedAnswers = 256

    /// Runs `body`, an answer to one of the session's requests, once per
    /// `commandID`. A repeat of the id (a retry after a dropped connection, a
    /// second tap) gets the first run's result and changes nothing, even
    /// while the first is still in flight. A run that failed is forgotten,
    /// so its retry runs again; the runner applies a command id once, so a
    /// failure after it arrived there can't apply it twice. With no
    /// `commandID`, `body` just runs.
    public func answerOnce(
        commandID: String?, sessionID: UUID,
        _ body: @escaping @Sendable () async throws -> [String: JSONValue]
    ) async throws -> [String: JSONValue] {
        guard let commandID else { return try await body() }
        let key = sessionID.uuidString + "|" + commandID
        if let earlier = answered[key] { return try await earlier.value }
        let task = Task { try await body() }
        answered[key] = task
        answeredOrder.append(key)
        if answeredOrder.count > Self.rememberedAnswers {
            answered.removeValue(forKey: answeredOrder.removeFirst())
        }
        do {
            return try await task.value
        } catch {
            if answered[key] == task {
                answered.removeValue(forKey: key)
                answeredOrder.removeAll { $0 == key }
            }
            throw error
        }
    }

    // MARK: - Interrupt

    /// Stop the SDK session's running turn, or with `force` kill its agent's
    /// process group (the runner stays for the next message). Returns at
    /// once: the caller waits for the turn to end. A session with no turn
    /// running is left alone, and so is one with no runner.
    /// `commandID` names the stop: a repeat with the same id is applied once
    /// (the web's Stop and Force stop send one per click). Nil mints one.
    public func interrupt(
        sessionID: UUID, force: Bool, origin: AgentInputOrigin, commandID: String? = nil
    ) async throws -> AgentInterruptOutcome {
        guard let session = session(sessionID) else { throw AgentInputError.sessionNotFound }
        guard session.agentRuntime == .sdk else {
            throw AgentInputError.terminalSession(name: session.name, verb: "interrupt")
        }
        guard let runtime else { throw AgentInputError.noRoute("This Crow process doesn't run the SDK runtime.") }
        if let earlier = appliedStop(sessionID: sessionID, commandID: commandID) { return earlier }
        let callerID = commandID
        func applied(_ outcome: AgentInterruptOutcome) -> AgentInterruptOutcome {
            if let callerID { appliedStops[sessionID] = (callerID, outcome) }
            return outcome
        }
        let info = runnerInfo(sessionID)
        if info.state == .stopped { return applied(.idle) }
        if !force, info.turnState != "running" { return applied(.idle) }
        let commandID = commandID ?? newCommandID().uuidString.lowercased()
        // The Stop sticks until the next message from someone (crow#1831):
        // a child notice doesn't start the next turn on its own. Marked
        // before the runtime answers, as `stopTurn` holds the queue first:
        // the turn can end while the stop is on its way. A stop the runtime
        // didn't take gives the mark back.
        let stoppedBefore = appState.agentStoppedAt[sessionID]
        let stoppedAt = now()
        appState.agentStoppedAt[sessionID] = stoppedAt
        do {
            if force {
                try await runtime.forceStop(session: sessionID, commandID: commandID)
            } else {
                try await runtime.interrupt(session: sessionID, commandID: commandID)
            }
        } catch {
            // Unless a message ended the hold meanwhile.
            if appState.agentStoppedAt[sessionID] == stoppedAt { appState.agentStoppedAt[sessionID] = stoppedBefore }
            throw AgentInputError.notDelivered(
                "The SDK runtime didn't take the \(force ? "force stop" : "interrupt"): \(error.localizedDescription)")
        }
        CrowLog.info("[AgentInput] \(origin.rawValue) \(force ? "force-stopped" : "interrupted") SDK session \(sessionID.uuidString)")
        attention?.noteInput(sessionID: sessionID, .stop, origin: origin)
        return applied(force ? .forceStopped : .interruptRequested)
    }

    /// The last stop applied to each SDK session under its caller's id, and
    /// what it came to. The web's **Stop all** sends its Stop again under the
    /// same id (crow#1831): the runner applies a repeated id once, and crowd
    /// leaves its own holds (the Stop mark, the queue's hold) as later input
    /// left them, rather than holding a turn someone started since.
    private var appliedStops: [UUID: (commandID: String, outcome: AgentInterruptOutcome)] = [:]

    /// What the session's last stop came to, if it went under `commandID`:
    /// a repeat is answered with that and changes nothing.
    public func appliedStop(sessionID: UUID, commandID: String?) -> AgentInterruptOutcome? {
        guard let commandID, let last = appliedStops[sessionID], last.commandID == commandID else { return nil }
        return last.outcome
    }

    // MARK: - Stop a task

    /// Stop one of an SDK session's tasks by its task id, or with nil every
    /// live task that isn't housekeeping (crow#1697). The rest of the
    /// session goes on: the turn, if one runs, and Claude Code with it.
    ///
    /// A named task must be one the session runs now, as its event store
    /// records it; a stop of all of them with no runner stops nothing (its
    /// tasks ended with it). Waits for the runner's answer, about 5 s at
    /// most per task. `commandID` names the stop: a repeat with the same id
    /// is applied once. Nil mints one.
    public func stopTask(
        sessionID: UUID, taskID: String?, origin: AgentInputOrigin, commandID: String? = nil
    ) async throws -> [AgentTaskStopOutcome] {
        guard let session = session(sessionID) else { throw AgentInputError.sessionNotFound }
        guard session.agentRuntime == .sdk else {
            throw AgentInputError.terminalSession(name: session.name, verb: "stopping a task")
        }
        guard let runtime else { throw AgentInputError.noRoute("This Crow process doesn't run the SDK runtime.") }
        if let taskID {
            guard let requests else { throw AgentInputError.requestsUnavailable }
            let tasks = try await requests.tasks(session: sessionID, includeEnded: true)
            guard let task = tasks.last(where: { $0.taskID == taskID }) else {
                throw AgentInputError.taskNotFound(name: session.name, taskID: taskID)
            }
            guard task.status.isLive else {
                throw AgentInputError.taskNotRunning(taskID: taskID, status: task.status.rawValue)
            }
        } else if runnerInfo(sessionID).state == .stopped {
            return []
        }
        guard runnerAttached(sessionID) else { throw AgentInputError.runnerDetached(name: session.name) }
        let commandID = commandID ?? newCommandID().uuidString.lowercased()
        let outcomes: [AgentTaskStopOutcome]
        do {
            outcomes = try await runtime.stopTask(session: sessionID, taskID: taskID, commandID: commandID)
        } catch {
            throw AgentInputError.notDelivered("The SDK runtime didn't take the task stop: \(error.localizedDescription)")
        }
        let stopped = outcomes.filter(\.stopped).count
        if !outcomes.isEmpty { attention?.noteInput(sessionID: sessionID, .stop, origin: origin) }
        CrowLog.info("[AgentInput] \(origin.rawValue) stopped \(stopped) of \(outcomes.count) task(s) "
            + "(\(taskID ?? "all")) of SDK session \(sessionID.uuidString)")
        return outcomes
    }
}

extension AgentRequestDecision {
    /// The decisions a runner carries out: allow once, allow for the session
    /// ("Always allow"), decline (the turn goes on) and cancel (the turn
    /// stops). `accept_always` would write a settings file, which Crow never
    /// does from an approval.
    public static let runtimeDecisions: [AgentRequestDecision] = [.accept, .acceptForSession, .decline, .cancel]
}
