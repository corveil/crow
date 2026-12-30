import CrowCore
import CrowIPC
import Foundation

/// What each session needs the operator for (crow#1987): the one place that
/// decides it. `needs_you` and `state` on `list-sessions` and `get-session`
/// rows come from here, and so do the sidebar's sections, the Inbox's count,
/// a snooze's wake and the move to Later after a week idle.
@MainActor
public enum SessionNeeds {
    /// `needs_you`: every reason, most urgent first, as `{kind, message,
    /// since}`, and `state`: `needs_you`, `working`, `later` or `done`. A
    /// snoozed session keeps its reasons, so `crow list-sessions` still says
    /// what it was set aside with.
    public static func fields(
        for session: Session, needs: [SessionNeed]
    ) -> [String: JSONValue] {
        [
            "needs_you": .array(needs.map { need in
                .object([
                    "kind": .string(need.kind.rawValue),
                    "message": .string(need.message),
                    "since": need.since.map { .string(SharedISO8601.fractional.string(from: $0)) } ?? .null,
                ])
            }),
            "state": .string(SessionState.of(session, needs: needs).rawValue),
        ]
    }

    /// The reasons for `session` now. `paneCommands` is one tmux read shared
    /// across sessions, as for ``AgentStateReport``; nil leaves an agent that
    /// exited to the marks its exit monitor made.
    public static func needs(
        for session: Session, appState: AppState, config: AppConfig?, paneCommands: [UUID: String]? = nil,
        now: Date = Date()
    ) -> [SessionNeed] {
        guard SessionSnooze.isOpen(session) else {
            return [reviewFailed(session, appState: appState), release(for: session, appState: appState)]
                .compactMap { $0 }
        }
        let state = agentState(for: session, appState: appState, paneCommands: paneCommands, now: now)
        var out: [SessionNeed] = []
        if state == .exited {
            // It can't take an answer, so a request it left open is stale.
            out.append(SessionNeed(
                .agentExited, message: "The agent isn't running.", since: exitedAt(session, appState: appState)))
        } else if let request = request(for: session, appState: appState) {
            out.append(request)
        } else if let failed = runFailed(session, appState: appState) {
            out.append(failed)
        }
        // A Manager has no PR. It can work on a release.
        if !session.isManager { out += pullRequestNeeds(for: session, appState: appState, config: config) }
        if let release = release(for: session, appState: appState) { out.append(release) }
        return out
    }

    // MARK: - The agent

    static func agentState(
        for session: Session, appState: AppState, paneCommands: [UUID: String]?, now: Date
    ) -> AgentReadinessState? {
        if session.agentRuntime == .sdk {
            return AgentStateReport.runtimeStatus(for: session, appState: appState, now: now).agentState
        }
        return AgentReadiness.state(
            AgentStateReport.inputs(for: session, appState: appState, paneCommands: paneCommands), now: now)
    }

    private static func exitedAt(_ session: Session, appState: AppState) -> Date? {
        AgentStateReport.agentTerminal(for: session, appState: appState)
            .flatMap { appState.agentExitedTerminals[$0.id]?.since }
    }

    /// The question, approval or plan the agent waits on.
    static func request(for session: Session, appState: AppState) -> SessionNeed? {
        if session.agentRuntime == .sdk {
            guard let request = AgentStateReport.publishedRuntimeStatus(for: session, appState: appState)?
                .pendingRequest, request.status == .pending else { return nil }
            let since = RuntimeSessionStatus.parseTimestamp(request.createdAt)
            if !request.kind.isApproval {
                return SessionNeed(.question, message: "The agent asked a question.", since: since)
            }
            if let tool = request.toolName, AgentRuntimeRequest.planTools.contains(tool) {
                return SessionNeed(.plan, message: "The agent has a plan for you to approve.", since: since)
            }
            return SessionNeed(
                .approval, message: "The agent waits for approval to use \(request.toolName ?? "a tool").",
                since: since)
        }
        guard let notification = appState.existingHookState(for: session.id)?.pendingNotification else { return nil }
        switch notification.notificationType {
        case "question":
            return SessionNeed(.question, message: "The agent asked a question.", since: notification.timestamp)
        case "permission_prompt":
            return SessionNeed(
                .approval, message: "The agent waits for your permission.", since: notification.timestamp)
        case let type where isIdleNotice(type):
            return nil
        default:
            let message = notification.message.trimmingCharacters(in: .whitespacesAndNewlines)
            return SessionNeed(
                .attention, message: message.isEmpty ? "The agent raised something." : message,
                since: notification.timestamp, ids: [message])
        }
    }

    /// A notification that only says the agent is at its prompt (Grok passes
    /// its own through): a finished turn, not a request.
    public nonisolated static func isIdleNotice(_ type: String) -> Bool { type.lowercased().contains("idle") }

    /// The agent's last run failed. A usage limit isn't one: it ends by
    /// itself, and Crow sends what it held back then (CROW-1541).
    static func runFailed(_ session: Session, appState: AppState) -> SessionNeed? {
        guard let hook = appState.existingHookState(for: session.id), hook.usageLimit == nil else { return nil }
        if session.agentRuntime == .sdk {
            guard let status = hook.runtimeStatus, status.latestRunStatus == .failed, status.activity == .waiting,
                  status.agentState != .usageLimited else { return nil }
            let why = status.lastErrorClass.map { " (\($0.rawValue.replacingOccurrences(of: "_", with: " ")))" } ?? ""
            return SessionNeed(
                .runFailed, message: "The agent's last run failed\(why).",
                since: status.latestRunCompletedAt.flatMap(RuntimeSessionStatus.parseTimestamp))
        }
        // Claude Code's `StopFailure`: the turn is over, nothing is asked, and
        // the session reads `waiting`. Codex reads the same after the operator
        // interrupts it, which is no failure.
        guard session.agentKind != .codex, hook.lastTurnFailed, hook.activityState == .waiting,
              hook.pendingNotification == nil, let ended = hook.lastTopLevelStopAt else { return nil }
        return SessionNeed(.runFailed, message: "The agent's last turn failed.", since: ended)
    }

    // MARK: - The pull request

    static func pullRequestNeeds(for session: Session, appState: AppState, config: AppConfig?) -> [SessionNeed] {
        var out: [SessionNeed] = []
        if let ask = mergeAsk(for: session, appState: appState, config: config) { out.append(ask) }
        // A verdict outlives its PR by a poll: a merged or closed one needs
        // nothing.
        let status = appState.prStatus[session.id]
        if status.map({ $0.isOpen && !$0.isMerged }) ?? true {
            if let merge = appState.autoMergeState[session.id], merge.phase == .blocked {
                out.append(SessionNeed(.mergeBlocked, message: merge.message, ids: [merge.reason]))
            }
            if let rebase = appState.autoRebaseState[session.id], rebase.phase == .blocked {
                out.append(SessionNeed(.rebaseStuck, message: rebase.message, ids: [rebase.reason]))
            }
        }
        if case .object = ReviewPromptStopJSON.field(for: session, appState: appState),
           let stop = appState.reviewPromptStops[session.id] {
            // Whole seconds, which is what `store.json` keeps.
            out.append(SessionNeed(
                .reviewStopped, message: stop.message, since: stop.since,
                ids: [String(Int(stop.since.timeIntervalSince1970))]))
        }
        if let offers = appState.prOffers[session.id], let offer = offers.first {
            out.append(SessionNeed(
                .secondPR, message: offer.headline, since: offer.since, ids: offers.map(\.url)))
        }
        return out
    }

    private static func mergeAsk(for session: Session, appState: AppState, config: AppConfig?) -> SessionNeed? {
        // Resolving the setting reads the config, so only for a PR that asks.
        guard let ask = appState.mergeAsks[session.id] else { return nil }
        let setting = SessionAutonomy.resolve(
            session: session, links: appState.links(for: session.id),
            worktrees: appState.worktrees(for: session.id), config: config)?.mode
        guard case .object = SessionAutonomyJSON.mergeAsk(for: session, appState: appState, setting: setting)
        else { return nil }
        return SessionNeed(.mergeAsk, message: ask.message, since: ask.since, ids: [ask.prURL])
    }

    /// A review Crow completed without a verdict (crow#1921), until it is
    /// reopened, finished by hand or archived, its PR is merged or closed, or
    /// the PR gets a newer review.
    static func reviewFailed(_ session: Session, appState: AppState) -> SessionNeed? {
        guard session.kind == .review, session.status == .completed, let why = session.reviewFailure
        else { return nil }
        if let status = appState.prStatus[session.id], !status.isOpen || status.isMerged { return nil }
        if let url = prURL(session, appState: appState), appState.sessions.contains(where: {
            $0.kind == .review && $0.id != session.id && $0.createdAt > session.createdAt
                && prURL($0, appState: appState) == url
        }) { return nil }
        return SessionNeed(.reviewFailed, message: "The review ended with no verdict: \(why)", since: session.updatedAt)
    }

    private static func prURL(_ session: Session, appState: AppState) -> String? {
        appState.links(for: session.id).first { $0.linkType == .pr }?.url
    }

    // MARK: - The release

    /// What the newest release `session` answers for waits on the operator for,
    /// with the `ids` of all that wait.
    /// A session that is over answers only for one that other releases wait
    /// for. When that one's session is gone, the primary Manager answers for it
    /// (crow#2019): its card is there, and only that frees the others.
    static func release(for session: Session, appState: AppState) -> SessionNeed? {
        let open = SessionSnooze.isOpen(session)
        let waits = appState.releaseWaits.filter { wait in
            guard open || wait.holdsLane else { return false }
            if wait.session == session.id { return true }
            return wait.holdsLane && session.id == AppState.managerSessionID
                && !appState.sessions.contains { $0.id == wait.session }
        }
        guard var need = waits.first?.need else { return nil }
        need.ids = waits.flatMap(\.need.ids)
        return need
    }

    // MARK: - A week idle

    /// Whether `session` has been idle for ``SessionSnooze/idleLimit``: open,
    /// not snoozed, with nothing running, queued or waiting on the operator,
    /// and no child still going. The primary Manager never is.
    ///
    /// The week counts from the last thing that happened to it: its agent's
    /// (``SessionInboxTime``), the operator opening it, a change to it, or its
    /// last snooze ending. A terminal session's counts from
    /// `terminalVisitsSince` at the earliest: nobody recorded it being opened
    /// before then.
    public static func idleForAWeek(
        _ session: Session, needs: [SessionNeed], appState: AppState, terminalVisitsSince: Date? = nil, now: Date
    ) -> Bool {
        guard session.id != AppState.managerSessionID, SessionSnooze.isOpen(session), !session.isSnoozed,
              needs.isEmpty, session.agentQueue?.entries.isEmpty != false else { return false }
        let last = SessionInboxTime.latest(
            createdAt: SessionInboxTime.inboxAt(for: session, appState: appState),
            [session.updatedAt, session.lastVisitedAt, session.snoozeEndedAt,
             session.agentRuntime == .sdk ? nil : terminalVisitsSince])
        guard now.timeIntervalSince(last) >= SessionSnooze.idleLimit else { return false }
        let hook = appState.existingHookState(for: session.id)
        if isWorking(session, appState: appState) || hook?.usageLimit != nil { return false }
        return !appState.sessions.contains {
            $0.parentSessionID == session.id && SessionChildren.holdsParent($0) && !$0.isSnoozed
        }
    }

    /// The agent is running a turn, or its background work is.
    static func isWorking(_ session: Session, appState: AppState) -> Bool {
        appState.existingHookState(for: session.id)?.activityState == .working
    }
}
