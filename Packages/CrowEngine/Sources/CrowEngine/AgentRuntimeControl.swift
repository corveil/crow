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

/// A file sent with an operator message (crow#1631): an upload crowd
/// resolved inside the session's artifact folder. The runner reads it: an
/// image also goes to Claude as an image block, and every file's path is
/// listed in the message's text.
public struct AgentRuntimeAttachment: Sendable, Equatable {
    /// Absolute, inside the session's artifact folder.
    public var path: String
    /// Its name there, which the timeline shows it by.
    public var name: String

    public init(path: String, name: String) {
        self.path = path
        self.name = name
    }

    public var json: JSONValue { .object(["path": .string(path), "name": .string(name)]) }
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
///
/// An empty `model` or `effort` puts it back to Claude Code's default (the
/// RPC and the CLI say `default`): the session keeps none, and the runner
/// clears it on the live query.
public struct AgentRuntimeOptionsChange: Sendable, Equatable {
    public var permissionMode: String?
    public var model: String?
    /// `low` … `max` (crow#1631), applied with `applyFlagSettings({effortLevel})`.
    public var effort: String?
    /// Claude Code's ultracode, on or off. The runner holds it and nothing
    /// saves it, as Claude Code itself doesn't.
    public var ultracode: Bool?

    public init(permissionMode: String? = nil, model: String? = nil, effort: String? = nil, ultracode: Bool? = nil) {
        self.ultracode = ultracode
        self.permissionMode = permissionMode
        self.model = model
        self.effort = effort
    }

    public var isEmpty: Bool { permissionMode == nil && model == nil && effort == nil && ultracode == nil }
}

/// What the runner did with an options change.
public enum AgentOptionsApplied: String, Sendable, Equatable {
    /// The live query has it.
    case now
    /// A turn is running: the live query gets it when the turn ends.
    case afterTurn = "after_turn"
    /// No live query (or no runner): the next one starts with it.
    case nextStart = "next_start"
}

/// What `setOptions` answered: when the change applies, and the permission
/// mode Claude Code says is in effect (which a model without auto mode, say,
/// may set to something other than what was asked).
public struct AgentOptionsReceipt: Sendable, Equatable {
    public var applied: AgentOptionsApplied
    public var permissionMode: String?

    public init(applied: AgentOptionsApplied, permissionMode: String? = nil) {
        self.applied = applied
        self.permissionMode = permissionMode
    }
}

/// One model the agent can run on, from Claude Code's
/// `initializationResult()` (crow#1631).
public struct AgentModelInfo: Sendable, Equatable {
    /// The id the SDK takes (`opus`, `claude-sonnet-5-5[1m]`, …).
    public var value: String
    public var displayName: String
    public var description: String
    /// Only these effort levels; empty when the model takes none.
    public var supportedEffortLevels: [String]
    public var supportsAutoMode: Bool
    /// The wire model an alias resolves to, when Claude Code says.
    public var resolvedModel: String?

    public init(
        value: String, displayName: String, description: String = "", supportedEffortLevels: [String] = [],
        supportsAutoMode: Bool = false, resolvedModel: String? = nil
    ) {
        self.value = value
        self.displayName = displayName
        self.description = description
        self.supportedEffortLevels = supportedEffortLevels
        self.supportsAutoMode = supportsAutoMode
        self.resolvedModel = resolvedModel
    }

    /// One entry of the runner's `options` answer.
    public init?(json: JSONValue) {
        guard let o = json.objectValue, let value = o["value"]?.stringValue, !value.isEmpty else { return nil }
        self.value = value
        displayName = o["display_name"]?.stringValue ?? value
        description = o["description"]?.stringValue ?? ""
        supportedEffortLevels = (o["supported_effort_levels"]?.arrayValue ?? []).compactMap(\.stringValue)
        supportsAutoMode = o["supports_auto_mode"]?.boolValue ?? false
        resolvedModel = o["resolved_model"]?.stringValue
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = [
            "value": .string(value), "display_name": .string(displayName), "description": .string(description),
            "supported_effort_levels": .array(supportedEffortLevels.map { .string($0) }),
            "supports_auto_mode": .bool(supportsAutoMode),
        ]
        if let resolvedModel { o["resolved_model"] = .string(resolvedModel) }
        return .object(o)
    }

    /// Whether `id` names this model: its id, or the wire model it resolves to.
    public func matches(_ id: String) -> Bool {
        id == value || id == resolvedModel
    }
}

/// The models an SDK session's agent can run on, and the options its runner
/// runs with now: the model and effort chosen, else the ones in effect.
public struct AgentRuntimeCatalog: Sendable, Equatable {
    public var models: [AgentModelInfo]
    public var model: String?
    public var effort: String?
    public var permissionMode: String?
    /// The runner says which model and effort are in effect when none was
    /// chosen. They follow the settings files, so the pickers read them again
    /// each time (``AgentRuntimeControl/refreshedCatalog(session:)``). False
    /// for a runner from an older bundle.
    public var reportsDefaults: Bool
    /// Whether ultracode is on. Nil when the runner or its Claude Code
    /// doesn't say, so it can't be set.
    public var ultracode: Bool?

    public init(
        models: [AgentModelInfo], model: String? = nil, effort: String? = nil, permissionMode: String? = nil,
        reportsDefaults: Bool = false, ultracode: Bool? = nil
    ) {
        self.ultracode = ultracode
        self.reportsDefaults = reportsDefaults
        self.models = models
        self.model = model
        self.effort = effort
        self.permissionMode = permissionMode
    }

    public func model(_ id: String?) -> AgentModelInfo? {
        guard let id else { return nil }
        return models.first { $0.matches(id) }
    }
}

/// The SDK view's composer options (crow#1631): the permission modes it
/// offers, their names and one-line descriptions, and the effort levels.
public enum AgentComposerOptions {
    /// The modes the picker and `crow set-agent-options` offer. Plan mode is
    /// its own feature; full access (`bypassPermissions`) is never offered,
    /// as no Crow launch uses it.
    public static let pickerModes = ["default", "acceptEdits", "auto"]
    /// Claude Code's effort levels.
    public static let effortLevels = ["low", "medium", "high", "xhigh", "max"]
    /// Codex's reasoning efforts (crow#1872): `model_reasoning_effort`'s
    /// values. The app-server protocol leaves the field an open string, and
    /// each model advertises its own subset, so this only keeps out a value
    /// no Codex model takes.
    public static let codexEffortLevels = ["none", "minimal", "low", "medium", "high", "xhigh"]

    /// The effort levels every model of `agent` picks from; none for an agent
    /// the runtime doesn't run, and none for OpenCode, Grok Build or
    /// Antigravity, whose models each name their own: only a session's model list says which. What
    /// may be asked for is ``effortProblem(_:agent:)``'s to say.
    public static func effortLevels(for agent: AgentKind) -> [String] {
        switch agent {
        case .claudeCode: effortLevels
        case .codex: codexEffortLevels
        default: []
        }
    }

    /// Why `effort` can't be one of `agent`'s, nil when it can. OpenCode's
    /// (crow#2037) is a variant the model names itself, so only its form is
    /// checked here (the runner's `EFFORT_RE`), and the session's own model
    /// list, once known, says whether the model has it (``refusal``). Grok
    /// Build's (crow#2042) are what its `reasoning_effort` option lists for
    /// the model, so the same holds for it, and for Antigravity's (crow#2044).
    public static func effortProblem(_ effort: String, agent: AgentKind) -> String? {
        if agent == .openCode {
            let ok = effort.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,63}/) != nil
            return ok ? nil : "\(effort) isn't an effort. OpenCode's are its model's variants, such as high."
        }
        if agent == .grok || agent == .antigravity {
            let ok = effort.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,63}/) != nil
            return ok ? nil : "\(effort) isn't an effort. \(CrowAttribution.agentDisplayName(for: agent))'s are its model's, such as high."
        }
        let levels = effortLevels(for: agent)
        return levels.contains(effort)
            ? nil : "Unknown effort \(effort). Use one of: \(levels.joined(separator: ", "))."
    }

    /// The modes the picker offers `agent`'s SDK session: ``pickerModes``,
    /// for Codex as for Claude Code (ADR 0042, decision 4). OpenCode's have
    /// Auto only where the operator chose it (`withoutAsking`, ADR 0050), and
    /// Grok Build has only Supervised (crow#2042). Antigravity has no Auto (crow#2044).
    public static func pickerModes(for agent: AgentKind, withoutAsking: Bool = false) -> [String] {
        let modes = AgentRuntimePermissionMode.modes(for: agent, withoutAsking: withoutAsking)
        return pickerModes.filter(modes.contains)
    }

    /// Whether `agent`'s Auto mode depends on the model: Claude Code's runs
    /// only on a model that `supportsAutoMode`. Codex's is its own reviewer
    /// (ADR 0042), so every Codex model takes it (crow#1872), and OpenCode's is
    /// the operator's choice for its kind, whatever the model (crow#2039).
    /// Offering and setting Auto both follow this, so neither refuses what the
    /// other offers.
    public static func autoModePerModel(for agent: AgentKind) -> Bool {
        agent == .claudeCode
    }

    /// What `--model` and `--effort` take to go back to Claude Code's
    /// default. Claude Code's model list may also name its default model
    /// with a `default` row.
    public static let defaultChoice = "default"

    public static func label(forMode mode: String) -> String {
        switch mode {
        case "default": "Supervised"
        case "acceptEdits": "Auto-accept edits"
        case "auto": "Auto"
        case "plan": "Plan"
        case "dontAsk": "Don't ask"
        default: mode
        }
    }

    /// The one line the picker shows under each mode. OpenCode's Auto has no
    /// sandbox or reviewer behind it, so it says what it does (crow#2039).
    /// Grok Build runs some commands unasked in every mode (crow#2040).
    public static func description(forMode mode: String, agent: AgentKind = .claudeCode) -> String {
        switch mode {
        case "auto" where agent == .openCode: "Runs everything without asking. OpenCode has no sandbox."
        case "default" where agent == .grok:
            "Asks before file changes and most commands. Grok runs simple ones, such as ls or mkdir, without asking."
        case "default": "Ask before commands and file changes."
        case "acceptEdits": "Auto-approve edits, ask before other actions."
        case "auto": "Approves routine actions automatically and asks before riskier ones."
        // Its plan mode asks before a change; it doesn't refuse one (crow#2043).
        case "plan" where agent == .antigravity: "Plans first. Asks before any change it makes meanwhile."
        case "plan": "Plans first, and changes nothing until the plan is approved."
        default: ""
        }
    }

    /// Why `change` doesn't fit the model it ends on, nil when it does: an
    /// effort level the model lacks, or auto mode on a model without it
    /// when `agent`'s Auto depends on the model (``autoModePerModel(for:)``).
    /// Unknown models (or an empty catalog) aren't checked.
    public static func refusal(
        model: String?, effort: String?, permissionMode: String?, catalog: AgentRuntimeCatalog?,
        agent: AgentKind = .claudeCode
    ) -> String? {
        guard let catalog, let info = catalog.model(model) else { return nil }
        if let effort {
            if info.supportedEffortLevels.isEmpty {
                return "\(info.displayName) takes no effort level."
            }
            if !info.supportedEffortLevels.contains(effort) {
                return "\(info.displayName) doesn't support effort \(effort). Use one of: "
                    + info.supportedEffortLevels.joined(separator: ", ") + "."
            }
        }
        if permissionMode == "auto", autoModePerModel(for: agent), !info.supportsAutoMode {
            return "\(info.displayName) doesn't support Auto mode. Use default or acceptEdits."
        }
        return nil
    }
}

/// A Stop the operator asked for (crow#1631), until its turn ends.
///
/// The runner interrupts the turn, closes the query when the turn hasn't
/// ended 10 s later, and reports Claude Code unresponsive 10 s after that
/// (`interrupt_unresponsive`). The phase follows those steps from the time
/// of the request, so a browser and the CLI agree on it without polling the
/// runner; the runner's report makes it unresponsive at once.
public struct AgentStopState: Sendable, Equatable {
    /// When the runner closes the query.
    public static let closeAfter: TimeInterval = 10
    /// When the stop counts as unresponsive, if the runner hasn't said so.
    public static let unresponsiveAfter: TimeInterval = 20

    public enum Phase: String, Sendable {
        /// Interrupted; waiting for the turn to end.
        case stopping
        /// The interrupt got no answer in time: the query is being closed.
        case closing
        /// Neither ended the turn. Force stop is the way out.
        case unresponsive
        /// Force stop is killing the agent's processes.
        case forceStopping = "force_stopping"
    }

    public var requestedAt: Date
    /// When the runner reported the stop unresponsive.
    public var unresponsiveAt: Date?
    public var forceRequestedAt: Date?

    public init(requestedAt: Date, unresponsiveAt: Date? = nil, forceRequestedAt: Date? = nil) {
        self.requestedAt = requestedAt
        self.unresponsiveAt = unresponsiveAt
        self.forceRequestedAt = forceRequestedAt
    }

    public func phase(at now: Date) -> Phase {
        if forceRequestedAt != nil { return .forceStopping }
        let elapsed = now.timeIntervalSince(requestedAt)
        if unresponsiveAt != nil || elapsed >= Self.unresponsiveAfter { return .unresponsive }
        return elapsed >= Self.closeAfter ? .closing : .stopping
    }

    public func json(at now: Date) -> JSONValue {
        var o: [String: JSONValue] = [
            "phase": .string(phase(at: now).rawValue),
            "requested_at": .string(AgentStopState.iso(requestedAt)),
        ]
        if let unresponsiveAt { o["unresponsive_at"] = .string(AgentStopState.iso(unresponsiveAt)) }
        if let forceRequestedAt { o["force_requested_at"] = .string(AgentStopState.iso(forceRequestedAt)) }
        return .object(o)
    }

    static func iso(_ date: Date) -> String {
        SharedISO8601.fractional.string(from: date)
    }
}

/// What stopping one of an SDK session's tasks did (crow#1697): the
/// runner's answer for that task. The session itself goes on: no turn is
/// interrupted, and Claude Code keeps running.
public struct AgentTaskStopOutcome: Sendable, Equatable {
    /// Why a stop didn't stop its task.
    public enum Reason {
        /// The runner never saw the task.
        public static let unknownTask = "unknown_task"
        /// It had already ended, or ended another way while the stop
        /// waited: ``status`` says how.
        public static let notRunning = "not_running"
        /// It hadn't ended when the runner's wait (about 5 s) ran out. The
        /// stop may still land.
        public static let timeout = "timeout"
        /// Claude Code can't stop this kind of task. On Claude Code 2.1.332
        /// it stops commands, Monitors and subagents alike.
        public static let unsupported = "unsupported"
        /// Claude Code refused the stop: ``error`` says why.
        public static let failed = "failed"
    }

    public var taskID: String
    /// The task ended as `stopped`.
    public var stopped: Bool
    /// How the task ended: `stopped`, or with ``Reason/notRunning`` the
    /// status it ended with. Nil when it hasn't ended.
    public var status: String?
    /// Why it wasn't stopped, nil when it was: one of ``Reason``.
    public var reason: String?
    /// Claude Code's own words, with ``Reason/failed`` or ``Reason/unsupported``.
    public var error: String?

    public init(taskID: String, stopped: Bool, status: String? = nil, reason: String? = nil, error: String? = nil) {
        self.taskID = taskID
        self.stopped = stopped
        self.status = status
        self.reason = reason
        self.error = error
    }

    /// One answer of the runner's `stop_task`.
    public init?(json: JSONValue) {
        guard let o = json.objectValue, let taskID = o["task_id"]?.stringValue else { return nil }
        self.taskID = taskID
        stopped = o["stopped"]?.boolValue ?? false
        status = o["status"]?.stringValue
        reason = o["reason"]?.stringValue
        error = o["error"]?.stringValue
    }

    public var json: [String: JSONValue] {
        var o: [String: JSONValue] = ["task_id": .string(taskID), "stopped": .bool(stopped)]
        if let status { o["status"] = .string(status) }
        if let reason { o["reason"] = .string(reason) }
        if let error { o["error"] = .string(error) }
        return o
    }
}

/// How full the context window is, from the runner's latest `usage.updated`
/// (crow#1631): the main conversation's last model call. Subagents' calls
/// don't count.
public struct AgentContextUsage: Sendable, Equatable {
    public var usedTokens: Int
    /// From the latest result's `modelUsage`; nil until one names it.
    public var windowTokens: Int?

    public init(usedTokens: Int, windowTokens: Int? = nil) {
        self.usedTokens = usedTokens
        self.windowTokens = windowTokens
    }

    public var json: JSONValue {
        .object([
            "used_tokens": .int(usedTokens),
            "window_tokens": windowTokens.map { .int($0) } ?? .null,
        ])
    }
}

/// The permission modes an SDK session may run in. Crow never runs an agent
/// with permissions bypassed.
public enum AgentRuntimePermissionMode {
    /// Every mode the runtime knows, for any harness.
    public static let all: [String] = ["default", "acceptEdits", "plan", "auto", "dontAsk"]

    /// The modes `agent`'s SDK session may run in (crow#1872): all five for
    /// Claude Code, and for Codex, whose runner maps each to an approval
    /// policy, a reviewer and a sandbox (ADR 0042, decision 4). OpenCode has
    /// `auto` only with `withoutAsking`, the operator's choice for its jobs or
    /// Managers (``SDKRuntimeSettings/runsWithoutAsking(agent:kind:)``, ADR
    /// 0050): with no sandbox and no reviewer it runs everything unasked. Grok
    /// Build has the two modes its protocol takes on every version Crow runs,
    /// `default` and `plan` (crow#2040). Antigravity has those and
    /// `acceptEdits` (crow#2044): its own `auto` runs commands unasked in a
    /// sandbox its file tools aren't in, so Crow doesn't offer it. None
    /// for an agent the runtime doesn't run.
    public static func modes(for agent: AgentKind, withoutAsking: Bool = false) -> [String] {
        switch agent {
        case .claudeCode, .codex: all
        case .openCode: all.filter { $0 != "auto" || withoutAsking }
        case .grok: ["default", "plan"]
        case .antigravity: ["default", "acceptEdits", "plan"]
        default: []
        }
    }

    /// Why `mode` isn't one `agent`'s session takes, for a refusal: the modes
    /// it does, and for OpenCode's `auto`, what would allow it.
    public static func unknownMode(_ modes: [String], asked mode: String, agent: AgentKind) -> String {
        let list = "Use one of: \(modes.joined(separator: ", "))."
        guard agent == .openCode, mode == "auto" else { return list }
        return list + " OpenCode has no sandbox, so auto is only for its jobs or Managers, once you choose it: "
            + "crow agents set --opencode-jobs-without-asking true or --opencode-managers-without-asking true."
    }

    /// The mode `agent`'s session runs in when `mode` is asked for: that one,
    /// or `default` for one the agent lacks (`auto` on OpenCode without the
    /// operator's choice, crow#2039, on Grok Build, crow#2042, or on Antigravity,
    /// crow#2044), as its runner starts it.
    public static func effective(_ mode: String, for agent: AgentKind, withoutAsking: Bool = false) -> String {
        let modes = modes(for: agent, withoutAsking: withoutAsking)
        return modes.isEmpty || modes.contains(mode) ? mode : "default"
    }

    /// The mode a session's first SDK start uses: what its terminal launch
    /// would use (D12). A work session starts in `plan`, or `auto` when
    /// `coderViewAutoPermissionMode` is on, as `setup.sh` launches it. A
    /// review (#1635) starts in `auto` when `reviewAutoPermissionMode` is on
    /// (its default), else `default`, as `launchAgent` launches one. A
    /// Manager starts in `auto` when `managerAutoPermissionMode` is on (ADR
    /// 0004, the default), else `default`. Never with permissions bypassed.
    ///
    /// `withoutAsking` is the operator's own choice for an OpenCode Manager
    /// (crow#2039): on, it starts in `auto` whatever the setting above says.
    /// Off, `auto` may still come back here; ``effective(_:for:withoutAsking:)``
    /// says OpenCode starts in `default` then.
    ///
    /// A scheduled job's session (#1633) gets its mode when the run creates
    /// it, from ``job(autoPermissionMode:)``, so the supervisor never falls
    /// back to this for one.
    public static func initial(
        for kind: SessionKind, coderViewAutoPermissionMode: Bool, reviewAutoPermissionMode: Bool = true,
        managerAutoPermissionMode: Bool = false, withoutAsking: Bool = false
    ) -> String {
        if withoutAsking { return "auto" }
        return switch kind {
        case .work: coderViewAutoPermissionMode ? "auto" : "plan"
        case .review: reviewAutoPermissionMode ? "auto" : "default"
        case .manager: managerAutoPermissionMode ? "auto" : "default"
        default: "default"
        }
    }

    /// A scheduled job's mode (#1633, D12): `auto` while
    /// `jobsAutoPermissionMode` is on, as its terminal launch passes
    /// `--permission-mode auto`, else `default`. `withoutAsking`, the
    /// operator's choice for OpenCode's jobs (crow#2039), is `auto` too.
    public static func job(autoPermissionMode: Bool, withoutAsking: Bool = false) -> String {
        autoPermissionMode || withoutAsking ? "auto" : "default"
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
    /// The ids of the tasks the runner runs that aren't ambient (crow#1696):
    /// background work that outlives its turn and ends with the runner.
    public var liveTasks: [String]
    /// The usage limit the runner last reported (crow#1623): set by its
    /// usage-limit notice or a turn that failed at the limit, cleared by a
    /// turn that completes or a rate-limit update with nothing rejected. Read
    /// it through ``usageLimitInForce(at:)``, which also ends it at its reset.
    /// Its `detectedAt` is the first report.
    public var usageLimit: AgentUsageLimit?
    /// When the runner last reported ``usageLimit``. Each report keeps the
    /// limit in force from that moment, however long ago it began.
    public var usageLimitReportedAt: Date?
    /// A Stop in progress (crow#1631), until its turn ends.
    public var stop: AgentStopState?
    /// The context window's use, from the runner's latest report.
    public var context: AgentContextUsage?
    /// The model Claude Code said it runs (`session.started`).
    public var model: String?
    /// It runs only because the operator began to type, and nothing has
    /// reached its agent: the session still counts as parked.
    public var warmed: Bool

    /// How long a limit the runtime gave no reset time for holds Crow's
    /// prompts: a bare rate limit may lift on its own.
    public static let limitWithoutReset: TimeInterval = 15 * 60

    public init(
        state: AgentRunnerState, pid: Int32? = nil, runnerID: String? = nil, connected: Bool = false,
        protocolVersion: Int? = nil, versions: [String: String] = [:], turnState: String? = nil,
        pendingRequests: [String] = [], liveTasks: [String] = [], usageLimit: AgentUsageLimit? = nil,
        usageLimitReportedAt: Date? = nil,
        stop: AgentStopState? = nil, context: AgentContextUsage? = nil, model: String? = nil,
        warmed: Bool = false
    ) {
        self.state = state
        self.pid = pid
        self.runnerID = runnerID
        self.connected = connected
        self.protocolVersion = protocolVersion
        self.versions = versions
        self.turnState = turnState
        self.pendingRequests = pendingRequests
        self.liveTasks = liveTasks
        self.usageLimit = usageLimit
        self.usageLimitReportedAt = usageLimitReportedAt
        self.stop = stop
        self.context = context
        self.model = model
        self.warmed = warmed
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
            "live_tasks": .array(liveTasks.map { .string($0) }),
            "usage_limit": AgentStateReport.usageLimitJSON(usageLimitInForce(at: Date())),
            "stop": stop?.json(at: Date()) ?? .null,
            "context": context?.json ?? .null,
            "model": model.map { .string($0) } ?? .null,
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
    /// The operator is typing to a parked session: start its runner and its
    /// agent for the message to come, or keep the ones typing started. Nothing
    /// goes to the model, a start that fails is only logged, and one no
    /// message uses is parked again. False when typing starts nothing here.
    @discardableResult
    func warm(session: UUID) async -> Bool
    /// Send an operator message. `commandID` is also the message's id in the
    /// conversation: its item and turn ids derive from it, and a resend with
    /// the same id is applied once. `attachments` are files the runner reads
    /// (crow#1631): their paths go in the text, images also as image blocks.
    func send(
        session: UUID, content: [AgentRuntimeContentBlock], attachments: [AgentRuntimeAttachment], commandID: UUID,
        mode: AgentRuntimeSendMode
    ) async throws
    /// Answer an approval or question.
    func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws
    /// Interrupt the turn. It escalates on its own; "unresponsive" arrives as an event.
    func interrupt(session: UUID, commandID: String) async throws
    /// Kill the agent's process group now. The runner stays for the next message.
    func forceStop(session: UUID, commandID: String) async throws
    /// Stop one of the session's tasks (a background command, Monitor,
    /// subagent or workflow) by its task id, or with nil every live task
    /// that isn't housekeeping (crow#1697). The session goes on: no turn is
    /// interrupted, and Claude Code is never restarted for it. Answers once
    /// each task has ended or the runner's wait (about 5 s) ran out, one
    /// outcome per task.
    func stopTask(session: UUID, taskID: String?, commandID: String) async throws -> [AgentTaskStopOutcome]
    /// Change the permission mode, model or effort, live and for later starts.
    /// The live query gets it now when no turn runs, else when the turn ends.
    @discardableResult
    func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
        -> AgentOptionsReceipt
    /// The models the session's agent can run on (crow#1631), read from the
    /// runner once and kept. The session's Claude Code isn't started for it,
    /// and nothing goes to the model.
    func catalog(session: UUID) async throws -> AgentRuntimeCatalog
    /// ``catalog(session:)``, asking the runner again: the model and effort in
    /// effect may have changed since. Never holds up a message to the session.
    func refreshedCatalog(session: UUID) async throws -> AgentRuntimeCatalog
    /// The catalog this session's runner reported, without asking it again.
    /// Nil until one has. Only this list may refuse an option.
    func cachedCatalog(session: UUID) -> AgentRuntimeCatalog?
    /// The catalog the runner of any session on `agent` reported last: what
    /// the pickers show until this session's own is known. Only the same
    /// agent's, so a Codex session never offers Claude Code's models
    /// (crow#1872). Never used to refuse an option, since another
    /// workspace's agent (another account or gateway) may offer other models.
    func latestCatalog(agent: AgentKind) -> AgentRuntimeCatalog?
    /// Stop the runner. When it returns, no process holds the conversation's
    /// transcript, so the session can resume it elsewhere.
    func stop(session: UUID, reason: String) async throws
    func status(session: UUID) async -> AgentRunnerInfo
    /// The latest known state, without waiting: for the session RPCs.
    func runnerInfo(session: UUID) -> AgentRunnerInfo
    /// Open the event store an SDK runner's events go to, if it isn't open
    /// yet (crow#1677). Throws `AgentRuntimeError.refused`, naming the cause,
    /// when it can't be: then no runner starts. `start` checks it too; a
    /// caller that changes a session before starting its runner checks it
    /// first, so a refusal leaves the session as it was.
    func openEventStore() async throws
}

extension AgentRuntimeControl {
    /// Nothing to open.
    public func openEventStore() async throws {}

    /// Typing starts nothing.
    public func warm(session: UUID) async -> Bool { false }

    /// A message with no attachments.
    public func send(session: UUID, content: [AgentRuntimeContentBlock], commandID: UUID, mode: AgentRuntimeSendMode) async throws {
        try await send(session: session, content: content, attachments: [], commandID: commandID, mode: mode)
    }

    /// A runtime whose catalog doesn't change.
    public func refreshedCatalog(session: UUID) async throws -> AgentRuntimeCatalog {
        try await catalog(session: session)
    }

    /// No other session's catalog to show.
    public func latestCatalog(agent: AgentKind) -> AgentRuntimeCatalog? { nil }

    /// A runtime that can't stop a task.
    public func stopTask(session: UUID, taskID: String?, commandID: String) async throws -> [AgentTaskStopOutcome] {
        throw AgentRuntimeError.refused("This SDK runtime can't stop a task.")
    }
}
