import CrowCore
import CrowIPC
import Foundation

/// `agent_state`, `last_prompt_at`, `agent_terminal_id` and `usage_limit` for
/// `get-session` and `list-sessions` (CROW-1475, CROW-1541).
///
/// Both RPCs call ``fields(for:appState:paneCommands:now:)`` so the two can
/// never disagree. The derivation itself is the pure ``AgentReadiness``.
@MainActor
public enum AgentStateReport {

    /// The session's agent pane: a work session's managed terminal, or a
    /// Manager's command terminal (Manager panes carry no `isManaged` flag).
    public static func agentTerminal(for session: Session, appState: AppState) -> SessionTerminal? {
        appState.terminals(for: session.id).first { $0.isAgentSurface(session: session) }
    }

    /// The derivation inputs for `session`. `paneCommands` is one
    /// ``TerminalRouter/paneCurrentCommands()`` read shared across sessions;
    /// nil means tmux couldn't answer, which disables only exit detection.
    public static func inputs(
        for session: Session, appState: AppState, paneCommands: [UUID: String]?
    ) -> AgentReadiness.Inputs {
        let terminal = agentTerminal(for: session, appState: appState)
        let hook = appState.existingHookState(for: session.id)
        return AgentReadiness.Inputs(
            hasAgentTerminal: terminal != nil,
            readiness: terminal.flatMap { appState.terminalReadiness[$0.id] },
            paneCommand: terminal.flatMap { paneCommands?[$0.id] },
            // The primary Manager's exit monitor, or a work terminal the agent
            // exit monitor / auto-respond marked exited (CROW-1540).
            processExited: (session.id == AppState.managerSessionID && appState.managerProcessExited)
                || terminal.map { appState.agentExitedTerminals[$0.id] != nil } == true,
            launchPending: hook?.agentLaunchPending ?? false,
            launchedAt: hook?.agentLaunchedAt,
            announcedAt: hook?.agentAnnouncedAt,
            activity: hook?.activityState ?? .idle,
            hasPendingNotification: hook?.pendingNotification != nil,
            turnEnded: hook?.lastTopLevelStopAt != nil,
            usageLimited: hook?.usageLimit != nil)
    }

    /// The JSON fields. Each is always present: `null` when the session has
    /// no agent terminal (`agent_state`, `agent_terminal_id`) or no prompt has
    /// been seen since `crowd` started (`last_prompt_at`). An SDK-runtime
    /// session reads its runtime instead, and adds ``runtimeFieldNames``.
    public static func fields(
        for session: Session,
        appState: AppState,
        paneCommands: [UUID: String]?,
        now: Date = Date()
    ) -> [String: JSONValue] {
        if session.agentRuntime == .sdk {
            return runtimeFields(for: session, appState: appState, now: now)
        }
        let state = AgentReadiness.state(
            inputs(for: session, appState: appState, paneCommands: paneCommands), now: now)
        let hook = appState.existingHookState(for: session.id)
        let lastPrompt = hook?.lastPromptAt
        // Fractional seconds: `crow send --wait-ack` compares this before and
        // after a send, and two prompts can land in the same second.
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [
            "agent_state": state.map { .string($0.rawValue) } ?? .null,
            "last_prompt_at": lastPrompt.map { .string(fmt.string(from: $0)) } ?? .null,
            "agent_terminal_id": agentTerminal(for: session, appState: appState)
                .map { .string($0.id.uuidString) } ?? .null,
            "usage_limit": usageLimitJSON(hook?.usageLimit),
        ]
    }

    // MARK: - SDK-runtime sessions (#1621)

    /// The fields only SDK-runtime sessions carry, on `list-sessions` and
    /// `get-session` alike. Terminal sessions never have them.
    public static let runtimeFieldNames = [
        "pending_request", "doing_now", "running_subagents", "background_tasks", "last_error_class",
        "working_since", "latest_run_completed_at", "unseen_completion", "parked_at",
    ]

    /// The SDK session's derived status as crowd last published it, or nil
    /// before the first publish: the first seconds after a restart, while the
    /// supervisor reattaches the runners and the event store loads.
    public static func publishedRuntimeStatus(for session: Session, appState: AppState) -> RuntimeSessionStatus? {
        appState.existingHookState(for: session.id)?.runtimeStatus
    }

    /// The SDK session's derived status as last published. With nothing
    /// published for it:
    /// - before the publisher has started, its runner isn't known yet, so it
    ///   reads as `starting` (not ready for input), never as `exited`: a
    ///   runner that is reattaching may be mid-turn;
    /// - after, the session has had no runner and no events (created, never
    ///   started), so it reads as having no runner (`exited`), unless crowd
    ///   parked its runner (crow#1818), which reads as `idle`.
    public static func runtimeStatus(
        for session: Session, appState: AppState, now: Date = Date()
    ) -> RuntimeSessionStatus {
        publishedRuntimeStatus(for: session, appState: appState)
            ?? RuntimeSessionStatus.derive(
                .init(runner: appState.runtimeStatusPublishing
                    ? RuntimeSessionStatusPublisher.phase(.gone, session: session) : .starting),
                now: now)
    }

    /// `agent_state` from the runtime, `agent_terminal_id` always null (the
    /// agent runs in a detached runner, not a pane), and the runtime fields.
    /// `parked_at` is when crowd parked the session's idle runner
    /// (crow#1818), null unless it is parked now.
    static func runtimeFields(for session: Session, appState: AppState, now: Date) -> [String: JSONValue] {
        let status = runtimeStatus(for: session, appState: appState, now: now)
        let hook = appState.existingHookState(for: session.id)
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let parkedAt = session.isAgentParked ? session.agentParkedAt : nil
        return [
            "agent_state": .string(status.agentState.rawValue),
            "last_prompt_at": hook?.lastPromptAt.map { .string(fmt.string(from: $0)) } ?? .null,
            "agent_terminal_id": .null,
            "usage_limit": usageLimitJSON(hook?.usageLimit),
            "pending_request": pendingRequestJSON(status.pendingRequest),
            "doing_now": status.doingNow.map { .string($0) } ?? .null,
            "running_subagents": .int(status.runningSubagents),
            "background_tasks": backgroundTasksJSON(status.backgroundTasks),
            "last_error_class": status.lastErrorClass.map { .string($0.rawValue) } ?? .null,
            "working_since": status.workingSince.map { .string($0) } ?? .null,
            "latest_run_completed_at": status.latestRunCompletedAt.map { .string($0) } ?? .null,
            "unseen_completion": .bool(status.unseenCompletion(since: session.lastVisitedAt ?? session.createdAt)),
            "parked_at": parkedAt.map { .string(fmt.string(from: $0)) } ?? .null,
        ]
    }

    /// `pending_request`: `{id, kind, tool_name, since, response_capability}`,
    /// or null. `response_capability` is `live`, or `message` for a request
    /// that is answered by sending a message and so doesn't block the turn
    /// the way a live one does. With `questions`, a question's questions too.
    /// An MCP server's form (an `mcp_elicitation` with questions, crow#1873)
    /// always has its `questions`, each with its `default` when it has one
    /// and `required` (true for a field the form can't send empty), and its
    /// `reason` (the server's message, and the defaults a field can't show):
    /// `crow approve --answer` names a field by its question's id, and
    /// `--answer id=` sends it empty rather than with its default.
    public static func pendingRequestJSON(
        _ request: AgentRuntimeRequest?, questions: Bool = false
    ) -> JSONValue {
        guard let request else { return .null }
        var object: [String: JSONValue] = [
            "id": .string(request.requestID),
            "kind": .string(request.kind.rawValue),
            "tool_name": request.toolName.map { .string($0) } ?? .null,
            "since": .string(request.createdAt),
            "response_capability": .string(request.responseCapability.type.rawValue),
        ]
        let form = request.kind == .mcpElicitation && !(request.questions ?? []).isEmpty
        if (questions && !request.kind.isApproval) || form {
            object["item_id"] = request.itemID.map { .string($0) } ?? .null
            object["questions"] = .array((request.questions ?? []).map { question in
                var entry: [String: JSONValue] = [
                    "id": .string(question.id),
                    "header": question.header.map { .string($0) } ?? .null,
                    "question": .string(question.question),
                    "multi_select": .bool(question.multiSelect),
                    "options": .array(question.options.map { option in
                        .object([
                            "label": .string(option.label),
                            "description": option.description.map { .string($0) } ?? .null,
                        ])
                    }),
                ]
                if form {
                    entry["default"] = question.defaultAnswer.map { .array($0.map { .string($0) }) } ?? .null
                    entry["required"] = .bool(question.required == true)
                }
                return .object(entry)
            })
        }
        if form { object["reason"] = request.reason.map { .string($0) } ?? .null }
        return .object(object)
    }

    /// `background_tasks` (crow#1696): the live tasks that aren't ambient,
    /// oldest first, whether or not a run is active, as
    /// `{task_id, kind, description, started_at, parent_task_id}`.
    /// `description` is never a full command line.
    public nonisolated static func backgroundTasksJSON(_ tasks: [AgentBackgroundTaskSummary]) -> JSONValue {
        .array(tasks.map { task in
            .object([
                "task_id": .string(task.taskID),
                "kind": .string(task.kind.rawValue),
                "description": .string(task.description),
                "started_at": .string(task.startedAt),
                "parent_task_id": task.parentTaskID.map { .string($0) } ?? .null,
            ])
        })
    }

    /// What `get-session-transcript`'s `include_agent_state` adds for an SDK
    /// session, so MCP's `get_session_activity` can prefer the runtime's view:
    /// `doing_now`, `pending_request` (with a question's questions),
    /// `running_subagents` and `background_tasks`. Empty for a terminal
    /// session.
    public static func transcriptRuntimeFields(
        for session: Session, appState: AppState, now: Date = Date()
    ) -> [String: JSONValue] {
        guard session.agentRuntime == .sdk else { return [:] }
        let status = runtimeStatus(for: session, appState: appState, now: now)
        return [
            "agent_runtime": .string(session.agentRuntime.rawValue),
            "doing_now": status.doingNow.map { .string($0) } ?? .null,
            "pending_request": pendingRequestJSON(status.pendingRequest, questions: true),
            "running_subagents": .int(status.runningSubagents),
            "background_tasks": backgroundTasksJSON(status.backgroundTasks),
        ]
    }

    /// `usage_limit` (CROW-1541): null unless the agent stopped at its usage
    /// limit. `resets_at` is null when Crow couldn't read a reset time.
    public nonisolated static func usageLimitJSON(_ limit: AgentUsageLimit?) -> JSONValue {
        guard let limit else { return .null }
        let fmt = ISO8601DateFormatter()
        return .object([
            "since": .string(fmt.string(from: limit.detectedAt)),
            "resets_at": limit.resetsAt.map { .string(fmt.string(from: $0)) } ?? .null,
            "source": .string(limit.source.rawValue),
            "message": limit.message.map { .string($0) } ?? .null,
        ])
    }
}
