import CrowCore
import CrowIPC
import Foundation

// The engine's port to crowd's SDK runtime supervisor (crow#1618, ADR 0035).
//
// An SDK session's agent runs in a detached runner process, not in a tmux
// pane. crowd's `AgentRuntimeSupervisor` starts, reattaches to and stops those
// runners; engine code (launch, routing, switching and recovery: #1622–#1625)
// reaches it through this protocol on `EngineContext.agentRuntime`, so it never
// depends on the daemon. Every call names the Crow session; calls for one
// session run in order.

/// How `send` treats a message that arrives while a turn is running. With no
/// turn running, every mode starts one.
public enum AgentRuntimeSendMode: String, Sendable, CaseIterable {
    /// Start a turn. While one is running, it waits in Claude Code's queue
    /// and runs as the next turn, as `queue` does.
    case start
    /// Put the message into the running turn now.
    case steer
    /// Hold it until the running turn ends, then run it as the next turn.
    case queue
}

/// One content block of an operator message.
public enum AgentRuntimeContentBlock: Sendable, Equatable {
    case text(String)
    /// An image, base64-encoded, with its media type (`image/png`, …).
    case image(mediaType: String, base64: String)

    /// The SDK's user-message content block.
    public var json: JSONValue {
        switch self {
        case .text(let text):
            .object(["type": .string("text"), "text": .string(text)])
        case .image(let mediaType, let base64):
            .object([
                "type": .string("image"),
                "source": .object([
                    "type": .string("base64"), "media_type": .string(mediaType), "data": .string(base64),
                ]),
            ])
        }
    }
}

/// The answer to an approval or question the agent waits on: the runtime
/// event contract's `respond` (ADR 0035).
public struct AgentRuntimeResponse: Sendable, Equatable {
    /// `accept`, `accept_for_session` (only where the request's
    /// `offered_decisions` has it), `decline` or `cancel`. A question is
    /// answered with `accept` and its `answers`.
    public var decision: AgentRequestDecision
    /// With `decline`: what the agent should do instead.
    public var feedback: String?
    /// A question's answers: question id (its text works too) → the chosen
    /// labels.
    public var answers: [String: [String]]?

    public init(decision: AgentRequestDecision, feedback: String? = nil, answers: [String: [String]]? = nil) {
        self.decision = decision
        self.feedback = feedback
        self.answers = answers
    }
}

/// A change to a running session's options. Nil fields stay as they are.
public struct AgentRuntimeOptionsChange: Sendable, Equatable {
    public var permissionMode: String?
    public var model: String?

    public init(permissionMode: String? = nil, model: String? = nil) {
        self.permissionMode = permissionMode
        self.model = model
    }
}

/// The permission modes an SDK session may run in. Crow never runs an agent
/// with permissions bypassed.
public enum AgentRuntimePermissionMode {
    public static let all: [String] = ["default", "acceptEdits", "plan", "auto", "dontAsk"]

    /// The mode a session's first SDK start uses: what its terminal launch
    /// would use (D12). A work session starts in `plan`, or `auto` when
    /// `coderViewAutoPermissionMode` is on, as `setup.sh` launches it.
    public static func initial(for kind: SessionKind, coderViewAutoPermissionMode: Bool) -> String {
        switch kind {
        case .work: coderViewAutoPermissionMode ? "auto" : "plan"
        // Only work sessions run on the SDK runtime in v1; #1633–#1635 set
        // the others' rules. `default` asks before anything runs.
        default: "default"
        }
    }
}

/// A runner's lifecycle as crowd sees it.
public enum AgentRunnerState: String, Sendable {
    /// No runner.
    case stopped
    /// Spawned; crowd is waiting for its socket and welcome.
    case starting
    /// Connected and serving the session.
    case running
    /// The connection dropped; crowd is reconnecting while the process lives.
    case reconnecting
    /// Asked to stop; crowd waits for it to exit.
    case stopping
    /// Speaks a protocol this crowd doesn't; it exits once idle and a fresh
    /// runner takes over.
    case replacing
}

/// `agent_runner` on `get-session` / `list-sessions` rows of SDK sessions.
public struct AgentRunnerInfo: Sendable, Equatable {
    public var state: AgentRunnerState
    public var pid: Int32?
    public var runnerID: String?
    public var connected: Bool
    /// The runner socket protocol it speaks.
    public var protocolVersion: Int?
    /// `bundle`, `node`, `sdk`, `claude` and `events` (the event contract).
    public var versions: [String: String]
    /// `not_started`, `idle`, `running` or `interrupted`, from its last welcome.
    public var turnState: String?
    public var pendingRequests: [String]
    /// The usage limit the runner last reported (crow#1623): set by its
    /// usage-limit notice or a turn that failed at the limit, cleared by a
    /// turn that completes or a rate-limit update with nothing rejected. Read
    /// it through ``usageLimitInForce(at:)``, which also ends it at its reset.
    /// Its `detectedAt` is the first report.
    public var usageLimit: AgentUsageLimit?
    /// When the runner last reported ``usageLimit``. Each report keeps the
    /// limit in force from that moment, however long ago it began.
    public var usageLimitReportedAt: Date?

    /// How long a limit the runtime gave no reset time for holds Crow's
    /// prompts: a bare rate limit may lift on its own.
    public static let limitWithoutReset: TimeInterval = 15 * 60

    public init(
        state: AgentRunnerState, pid: Int32? = nil, runnerID: String? = nil, connected: Bool = false,
        protocolVersion: Int? = nil, versions: [String: String] = [:], turnState: String? = nil,
        pendingRequests: [String] = [], usageLimit: AgentUsageLimit? = nil, usageLimitReportedAt: Date? = nil
    ) {
        self.state = state
        self.pid = pid
        self.runnerID = runnerID
        self.connected = connected
        self.protocolVersion = protocolVersion
        self.versions = versions
        self.turnState = turnState
        self.pendingRequests = pendingRequests
        self.usageLimit = usageLimit
        self.usageLimitReportedAt = usageLimitReportedAt
    }

    /// The runner's usage limit while it lasts, counted from its latest
    /// report (``usageLimitReportedAt``): until a reset time still ahead at
    /// that report, else for ``limitWithoutReset`` after it. So a limit the
    /// runner keeps reporting stays in force, and a report that comes after
    /// the old reset time passed (the account is still limited) starts a
    /// new window instead of reading the stale reset as lifted.
    public func usageLimitInForce(at now: Date) -> AgentUsageLimit? {
        guard let usageLimit else { return nil }
        let reported = usageLimitReportedAt ?? usageLimit.detectedAt
        if let resetsAt = usageLimit.resetsAt, resetsAt > reported { return now < resetsAt ? usageLimit : nil }
        return now.timeIntervalSince(reported) < Self.limitWithoutReset ? usageLimit : nil
    }

    public static let stopped = AgentRunnerInfo(state: .stopped)

    public var json: JSONValue {
        .object([
            "state": .string(state.rawValue),
            "pid": pid.map { .int(Int($0)) } ?? .null,
            "runner_id": runnerID.map { .string($0) } ?? .null,
            "connected": .bool(connected),
            "protocol": protocolVersion.map { .int($0) } ?? .null,
            "versions": versions.isEmpty ? .null : .object(versions.mapValues { .string($0) }),
            "turn_state": turnState.map { .string($0) } ?? .null,
            "pending_requests": .array(pendingRequests.map { .string($0) }),
            "usage_limit": AgentStateReport.usageLimitJSON(usageLimitInForce(at: Date())),
        ])
    }

    /// The row field: the runner for an SDK session, null for a terminal one.
    public static func field(for session: Session, runtime: (any AgentRuntimeControl)?) -> JSONValue {
        guard session.agentRuntime == .sdk else { return .null }
        return (runtime?.runnerInfo(session: session.id) ?? .stopped).json
    }
}

public enum AgentRuntimeError: Error, LocalizedError, Equatable {
    /// `start` refused: the flag, the session, the host or a live terminal agent.
    case refused(String)
    /// No runner serves this session.
    case notRunning
    /// The runner answered a command with an error.
    case runnerFailed(String)
    /// The runner didn't answer in time, or the connection dropped first.
    /// Retrying with the same command id is safe: the runner applies a
    /// command once.
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .refused(let why): why
        case .notRunning: "The session's SDK runtime isn't running."
        case .runnerFailed(let why): why
        case .unavailable(let why): why
        }
    }
}

/// crowd's SDK runtime supervisor, as engine code sees it.
public protocol AgentRuntimeControl: AnyObject, Sendable {
    /// Start the session's runner, or return the one already serving it.
    func start(session: UUID) async throws -> AgentRunnerInfo
    /// Send an operator message. `commandID` is also the message's id in the
    /// conversation: its item and turn ids derive from it, and a resend with
    /// the same id is applied once.
    func send(session: UUID, content: [AgentRuntimeContentBlock], commandID: UUID, mode: AgentRuntimeSendMode) async throws
    /// Answer an approval or question.
    func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws
    /// Interrupt the turn. It escalates on its own; "unresponsive" arrives as an event.
    func interrupt(session: UUID, commandID: String) async throws
    /// Kill the agent's process group now. The runner stays for the next message.
    func forceStop(session: UUID, commandID: String) async throws
    /// Change the permission mode or model, live and for later starts.
    func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
    /// Stop the runner. When it returns, no process holds the conversation's
    /// transcript, so the session can resume it elsewhere.
    func stop(session: UUID, reason: String) async throws
    func status(session: UUID) async -> AgentRunnerInfo
    /// The latest known state, without waiting: for the session RPCs.
    func runnerInfo(session: UUID) -> AgentRunnerInfo
}
