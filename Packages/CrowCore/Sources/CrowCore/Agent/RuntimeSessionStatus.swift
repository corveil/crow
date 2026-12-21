import Foundation

// What an SDK-runtime session's status reads as (#1621): the `activity`,
// `attention` and `agent_state` every Crow surface already shows for a
// terminal session, plus the runtime-only fields (`doing_now`,
// `pending_request`, …), derived from the session's projections (#1619) and
// its runner (#1618).
//
// A terminal session gets these from Claude Code's hooks and its tmux pane.
// An SDK session has no pane, and its projections know more than hooks can
// say, so for an SDK session this derivation is the one source: hooks still
// arrive, but no longer move its state.

/// The session's runner, as the status derivation reads it.
public enum RuntimeRunnerPhase: String, Sendable, Equatable {
    /// No runner serves the session: it exited or was stopped, never started,
    /// or the session fell back to the terminal.
    case gone
    /// Spawned, and its agent hasn't announced itself (`init`) yet.
    case starting
    /// Up: connected, or reconnecting while its process lives.
    case live
    /// No runner serves the session because crowd parked it while it was idle
    /// (crow#1818): the next input that must reach the agent starts one on
    /// the same conversation. It reads as a live runner's idle session does,
    /// never as `exited`.
    case parked
}

/// What a pending request asks of the operator, as `attention` names it.
public enum RuntimeAttention: String, Sendable, Equatable {
    /// An approval of any kind: a command, a file change, an MCP elicitation,
    /// a plan (an `ExitPlanMode` request is an ordinary approval).
    case permissionPrompt = "permission_prompt"
    /// A question for the operator to answer.
    case question
}

/// One SDK session's status, derived. ``derive(_:now:)`` is the table;
/// ``publish(_:previous:now:)`` adds the hold before leaving `working`.
public struct RuntimeSessionStatus: Sendable, Equatable {
    public var runner: RuntimeRunnerPhase
    public var activity: AgentActivityState
    public var attention: RuntimeAttention?
    /// When the request behind `attention` opened.
    public var attentionSince: Date?
    public var agentState: AgentReadinessState
    /// The request the session is blocked on: approvals ahead of questions,
    /// newer ahead of older. Reported whatever the runner's state, since it
    /// is what the store holds; `attention` is set only while a runner can
    /// take the answer.
    public var pendingRequest: AgentRuntimeRequest?
    /// A short line about what the agent is doing; nil unless the session is
    /// working, or waiting on a request.
    public var doingNow: String?
    public var runningSubagents: Int
    /// The live tasks that aren't housekeeping, oldest first, whether or not
    /// a run is active (crow#1696): the status row's `background_tasks`.
    public var backgroundTasks: [AgentBackgroundTaskSummary]
    public var lastErrorClass: AgentFailureClass?
    public var lastError: String?
    /// ISO-8601 in UTC: when the current working stretch began. Nil unless a
    /// run is active, or background work keeps the session working.
    public var workingSince: String?
    /// The active run's status, else the latest run's. Nil before the first.
    public var latestRunStatus: AgentRunStatus?
    /// ISO-8601 in UTC: when the latest run ended.
    public var latestRunCompletedAt: String?
    /// For `usage_limited`: when the limit lifts.
    public var usageLimitResetsAt: Date?
    /// Set while `working` is held after the run ended
    /// (``workingExitHold``), or after background work ended
    /// (``backgroundExitHold``): when the hold ends.
    public var holdingWorkingUntil: Date?
    /// Background work alone keeps the session working (crow#1696): no run
    /// is active. `activity` reads `working` and `agent_state` reads `idle`,
    /// since a message now starts a run, as at Claude Code's own prompt with
    /// a background command running.
    public var workingInBackground: Bool

    public init(
        runner: RuntimeRunnerPhase, activity: AgentActivityState, attention: RuntimeAttention? = nil,
        attentionSince: Date? = nil, agentState: AgentReadinessState,
        pendingRequest: AgentRuntimeRequest? = nil, doingNow: String? = nil, runningSubagents: Int = 0,
        backgroundTasks: [AgentBackgroundTaskSummary] = [],
        lastErrorClass: AgentFailureClass? = nil, lastError: String? = nil, workingSince: String? = nil,
        latestRunStatus: AgentRunStatus? = nil, latestRunCompletedAt: String? = nil,
        usageLimitResetsAt: Date? = nil, holdingWorkingUntil: Date? = nil, workingInBackground: Bool = false
    ) {
        self.runner = runner
        self.activity = activity
        self.attention = attention
        self.attentionSince = attentionSince
        self.agentState = agentState
        self.pendingRequest = pendingRequest
        self.doingNow = doingNow
        self.runningSubagents = runningSubagents
        self.backgroundTasks = backgroundTasks
        self.lastErrorClass = lastErrorClass
        self.lastError = lastError
        self.workingSince = workingSince
        self.latestRunStatus = latestRunStatus
        self.latestRunCompletedAt = latestRunCompletedAt
        self.usageLimitResetsAt = usageLimitResetsAt
        self.holdingWorkingUntil = holdingWorkingUntil
        self.workingInBackground = workingInBackground
    }

    /// The facts the derivation reads.
    public struct Inputs: Sendable, Equatable {
        public var runner: RuntimeRunnerPhase
        /// The session's status row; nil before its first event.
        public var status: AgentSessionStatus?
        /// The session's pending requests, in any order.
        public var pendingRequests: [AgentRuntimeRequest]

        public init(
            runner: RuntimeRunnerPhase, status: AgentSessionStatus? = nil,
            pendingRequests: [AgentRuntimeRequest] = []
        ) {
            self.runner = runner
            self.status = status
            self.pendingRequests = pendingRequests
        }
    }

    /// How long `working` is held after a run ends before the session is
    /// published as anything else. A queued message or a steer starts the
    /// next run moments after the last one ends; without the hold the
    /// session would blink to `done` between them, and the browser, which
    /// derives "Task complete" from `activity`, would announce it. A state
    /// that needs the operator (a pending request, a failed run) is not held.
    public static let workingExitHold: TimeInterval = 2

    /// How long `working` is held after the last background task ends with
    /// no run active (crow#1696). Claude Code wakes the agent to read a
    /// task's end with a run of its own; this covers the wait for it, so
    /// the session doesn't flash `done`, and flag a completion, in between.
    /// The runner's idle check waits as long for that run (`taskWake` in
    /// `runner-core.mjs`).
    public static let backgroundExitHold: TimeInterval = 5

    // MARK: - The table

    /// The status `inputs` read as at `now`. The first row that matches wins:
    ///
    /// | Runtime state | activity | attention | agent_state |
    /// |---|---|---|---|
    /// | Runner gone | idle | – | exited |
    /// | Runner starting | idle | – | starting |
    /// | Approval pending | waiting | permission_prompt | waiting_permission |
    /// | Question pending | waiting | question | waiting_permission |
    /// | Usage limit, resets later, no run active | waiting | – | usage_limited |
    /// | Run active | working | – | working |
    /// | Latest run failed | waiting | – | idle |
    /// | Background work keeps it working | working | – | idle |
    /// | Latest run completed | done | – | idle |
    /// | Interrupted, cancelled, or no run yet | idle | – | idle |
    ///
    /// A parked runner (crow#1818) reads through the same rows as a live one
    /// from "Approval pending" on: a message starts a new runner, so the
    /// agent takes input. crowd parks only a runner with no run active, no
    /// request open and no background work, so it reads `idle` in practice.
    ///
    /// Background work is a live task that outlived its turn: a background
    /// command or subagent (``AgentTaskKind/keepsSessionWorking`` says which
    /// kinds). Until the last one ends the session reads `working` and flags
    /// no completion; then it reads as the run's end did. A failed run still
    /// shows at once: it needs the operator, whatever runs on. `agent_state`
    /// says whether the agent takes input, not whether work runs: with no run
    /// active a message starts one, so it reads `idle`, and `crow send
    /// --wait-ready` and `crow wait --until idle` don't wait on a background
    /// command that may never end, such as a dev server.
    public static func derive(_ inputs: Inputs, now: Date) -> RuntimeSessionStatus {
        let row = inputs.status
        let pending = orderedPending(inputs.pendingRequests).first
        let active = row?.activeTurnID != nil
        let background = row?.isWorkingInBackground == true && row?.runStatus != .failed
        var out = RuntimeSessionStatus(
            runner: inputs.runner, activity: .idle, agentState: .idle,
            pendingRequest: pending,
            runningSubagents: row?.runningSubagents ?? 0,
            backgroundTasks: row?.backgroundTasks ?? [],
            lastErrorClass: row?.lastErrorClass, lastError: row?.lastError,
            workingSince: active || background ? row?.activityStartedAt : nil,
            latestRunStatus: row?.runStatus,
            latestRunCompletedAt: row?.latestTurnCompletedAt)

        switch inputs.runner {
        case .gone:
            out.agentState = .exited
            out.workingSince = nil
            return out
        case .starting:
            out.agentState = .starting
            out.workingSince = nil
            return out
        case .live, .parked:
            break
        }

        if let pending {
            let question = !pending.kind.isApproval
            out.activity = .waiting
            out.attention = question ? .question : .permissionPrompt
            out.attentionSince = parseTimestamp(pending.createdAt)
            out.agentState = .waitingPermission
            out.doingNow = question
                ? "Waiting for your answer"
                : capped("Waiting for approval: \(pending.toolName ?? "a tool")")
            return out
        }

        if !active, row?.lastErrorClass == .usageLimit,
           let reset = row?.lastErrorResetAt.flatMap(parseTimestamp), reset > now {
            out.activity = .waiting
            out.agentState = .usageLimited
            out.usageLimitResetsAt = reset
            return out
        }

        if active || background {
            out.activity = .working
            out.agentState = active ? .working : .idle
            out.workingInBackground = !active
            out.doingNow = row?.doingNow.map(capped) ?? "Working"
            return out
        }

        switch row?.runStatus {
        case .completed?:
            out.activity = .done
        case .failed?:
            out.activity = .waiting
        default:
            out.activity = .idle
        }
        return out
    }

    // MARK: - The hold

    /// What to publish, given the `derived` status and the one published
    /// `previous`ly. Leaving `working` for anything but a pending request,
    /// `exited`, `usage_limited` or a failed run waits until the run has
    /// stayed ended for ``workingExitHold``: until then the session still
    /// reads `working`, and ``holdingWorkingUntil`` says when to look again.
    /// A run that starts inside the hold keeps `working` (and its
    /// `working_since`) unbroken.
    ///
    /// A failed run needs the operator, so it shows at once (#1627). Holding
    /// it would buy nothing: it reads `waiting` with no attention, which fires
    /// no browser notification, and the PR gates treat only `idle` and `done`
    /// as settled.
    ///
    /// Background work (crow#1696) keeps `activity` at `working` on its own.
    /// A run that ends while it runs still holds `agent_state` at `working`
    /// for ``workingExitHold``, as a run ending with none would, so a queued
    /// message's run reads as one stretch. When the last task ends with no
    /// run active, the hold is ``backgroundExitHold``, covering the run
    /// Claude Code wakes the agent with to read it.
    public static func publish(
        _ derived: RuntimeSessionStatus, previous: RuntimeSessionStatus?, now: Date
    ) -> RuntimeSessionStatus {
        guard let previous, previous.activity == .working else { return derived }
        if derived.activity == .working {
            var out = derived
            // One working stretch keeps one start, across a queued or steered
            // next run.
            out.workingSince = previous.workingSince ?? derived.workingSince
            if derived.workingInBackground, previous.agentState == .working {
                let deadline = previous.holdingWorkingUntil ?? now.addingTimeInterval(workingExitHold)
                if now < deadline {
                    out.agentState = .working
                    out.holdingWorkingUntil = deadline
                }
            }
            return out
        }
        switch derived.agentState {
        case .waitingPermission, .exited, .usageLimited:
            return derived
        default:
            break
        }
        if derived.latestRunStatus == .failed { return derived }
        // A status held at `working` is never background work's own: its
        // deadline stands. Background work that just ended starts a hold of
        // its own, whatever was held while it ran.
        let deadline = previous.workingInBackground
            ? now.addingTimeInterval(backgroundExitHold)
            : previous.holdingWorkingUntil ?? now.addingTimeInterval(workingExitHold)
        guard now < deadline else { return derived }
        var held = derived
        held.activity = .working
        // The agent is at its prompt once its run has ended: a hold that
        // follows background work, or one already reading `idle`, keeps it so.
        held.agentState = previous.workingInBackground || previous.agentState != .working
            ? derived.agentState : .working
        held.attention = nil
        held.attentionSince = nil
        held.doingNow = previous.doingNow
        held.workingSince = previous.workingSince
        held.holdingWorkingUntil = deadline
        return held
    }

    // MARK: - Readers

    /// True when the latest run completed (not interrupted or cancelled)
    /// after `seenAt`: the operator's last visit, or the session's creation
    /// when it was never opened, so a session started in the background
    /// still flags its first finished run. False while the session works:
    /// while `working` is held, or background work keeps it working
    /// (crow#1696).
    public func unseenCompletion(since seenAt: Date) -> Bool {
        guard activity != .working, holdingWorkingUntil == nil, latestRunStatus == .completed,
              let completed = latestRunCompletedAt.flatMap(Self.parseTimestamp) else { return false }
        return completed > seenAt
    }

    /// A runner is up to take input.
    public var runnerIsLive: Bool { runner == .live }

    /// The agent takes a prompt now, what the PR automation gates call a
    /// launched agent: a runner is up, or crowd parked it (crow#1818) and the
    /// prompt starts a new one.
    public var agentTakesInput: Bool { runner == .live || runner == .parked }

    /// `requests` still pending, the one the status names first, in the
    /// projection's order (``AgentProjection/namesFirst(_:_:)``). Ties keep
    /// their order: the event store hands requests over in the projection's
    /// order already, so this names the same first request as the status row.
    public static func orderedPending(_ requests: [AgentRuntimeRequest]) -> [AgentRuntimeRequest] {
        requests
            .filter { $0.status == .pending }
            .enumerated()
            .sorted { a, b in AgentProjection.namesFirst(a.element, b.element) ?? (a.offset < b.offset) }
            .map(\.element)
    }

    /// ISO-8601, with or without fractional seconds.
    public static func parseTimestamp(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }

    private static func capped(_ line: String) -> String {
        guard line.count > AgentProjection.maxDoingNowLength else { return line }
        return String(line.prefix(AgentProjection.maxDoingNowLength - 1)) + "…"
    }
}
