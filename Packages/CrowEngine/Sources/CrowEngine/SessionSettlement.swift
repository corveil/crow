import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

// Settling a session (crow#1827, the `threads.settle` trial flag).
//
// A session can be set aside as done for now without ending it. Settled is an
// attention state beside `status`, never a status of its own: the session
// stays active, paused or in review, keeps its worktree, branch, terminals and
// links, and moves to the sidebar's collapsed Settled section. Its SDK runner
// is parked once nothing holds it (crow#1818's park, at once instead of after
// 10 idle minutes). Any new turn, from any origin, and any new approval or
// question brings it back (`Session.unsettledAt`).
//
// Auto-settle does the same to an open session that has sat idle for 7 days
// with nothing pending. It runs in the tracker's pass, beside auto-complete
// and cleanup, which don't change: settled is not completed, so retention
// never deletes a session for being settled.

/// The rules, the auto-settle decision and the JSON fields for settled
/// sessions (crow#1827).
public enum SessionSettlement {

    /// How long an open session sits idle before auto-settle sets it aside.
    public static let autoSettleIdle: TimeInterval = 7 * 24 * 60 * 60

    // MARK: - By hand

    /// Why `session` can't be settled, nil when it can. `requestOpen`: an
    /// approval or question waits on the operator. A settled session never
    /// waits on anyone: a request that opens later brings it back, and one
    /// already open must be answered first.
    public static func settleRefusal(_ session: Session, requestOpen: Bool) -> String? {
        if session.id == AppState.managerSessionID {
            return "The primary Manager is never settled: it is the session every other path types into."
        }
        if session.kind == .job {
            return "Session \(session.name) is a job run, which ends on its own: job sessions are never settled."
        }
        switch session.status {
        case .completed, .archived:
            return "Session \(session.name) is \(session.status.rawValue), so it is out of the open sections "
                + "already: only an active, paused or in-review session is settled."
        case .active, .paused, .inReview:
            break
        }
        if requestOpen {
            return "Session \(session.name) is waiting on you (an approval or a question). Answer it first, "
                + "or stop the turn with crow interrupt, then settle it."
        }
        return nil
    }

    // MARK: - Auto-settle

    /// What auto-settle reads for one session.
    public struct Inputs: Sendable {
        public var session: Session
        /// The latest of its creation, its last prompt (an SDK run's start),
        /// its latest run's end and ``Session/unsettledAt``
        /// (``lastActiveAt(createdAt:_:)``).
        public var lastActiveAt: Date
        /// An approval or question is open.
        public var requestOpen: Bool
        /// A turn runs, or background work (a background command, Monitor or
        /// subagent) is live.
        public var working: Bool
        /// Crow holds a prompt for it (auto-respond, held or in flight), or a
        /// message waits in its SDK queue.
        public var promptHeld: Bool
        /// It has a PR link whose PR is open, or not known to be closed: it
        /// waits for the PR, which completes it when it merges or closes.
        public var prOpen: Bool

        public init(
            session: Session, lastActiveAt: Date, requestOpen: Bool = false, working: Bool = false,
            promptHeld: Bool = false, prOpen: Bool = false
        ) {
            self.session = session
            self.lastActiveAt = lastActiveAt
            self.requestOpen = requestOpen
            self.working = working
            self.promptHeld = promptHeld
            self.prOpen = prOpen
        }
    }

    /// Why auto-settle leaves a session alone.
    public enum Hold: String, Equatable, Sendable, CaseIterable {
        /// Not active, paused or in review.
        case notOpen
        /// The primary Manager is never settled.
        case primaryManager
        /// A job run ends on its own.
        case job
        /// Settled already.
        case settled
        /// `crow set-auto-settle off`.
        case autoSettleOff
        /// An approval or question is open.
        case requestOpen
        /// A turn runs, or background work is live.
        case working
        /// Crow holds a prompt for it, or a message is queued.
        case promptHeld
        /// Its PR is open, or not known to be closed.
        case prOpen
        /// Active within the last 7 days.
        case recentlyActive
    }

    /// Why auto-settle leaves `inputs`' session alone at `now`, nil when it
    /// settles it. A session settles once it has been idle for
    /// ``autoSettleIdle`` or longer.
    public static func autoSettleHold(_ inputs: Inputs, now: Date) -> Hold? {
        let session = inputs.session
        guard session.status == .active || session.status == .paused || session.status == .inReview else {
            return .notOpen
        }
        if session.id == AppState.managerSessionID { return .primaryManager }
        if session.kind == .job { return .job }
        if session.settledAt != nil { return .settled }
        if session.autoSettleDisabled { return .autoSettleOff }
        if inputs.requestOpen { return .requestOpen }
        if inputs.working { return .working }
        if inputs.promptHeld { return .promptHeld }
        if inputs.prOpen { return .prOpen }
        if now.timeIntervalSince(inputs.lastActiveAt) < autoSettleIdle { return .recentlyActive }
        return nil
    }

    /// The sessions auto-settle sets aside now, in `candidates`' order.
    public static func decideAutoSettle(_ candidates: [Inputs], now: Date) -> [UUID] {
        candidates.filter { autoSettleHold($0, now: now) == nil }.map(\.session.id)
    }

    /// The latest of `createdAt` and every date given.
    public static func lastActiveAt(createdAt: Date, _ dates: [Date?]) -> Date {
        SessionInboxTime.latest(createdAt: createdAt, dates)
    }

    /// `session`'s auto-settle inputs from what `appState` holds now.
    /// `heldPrompts`: the sessions auto-respond holds a prompt for, or has
    /// one in flight to (``AutoRespondCoordinator/sessionsWithHeldPrompts``).
    ///
    /// A terminal session's last prompt is in memory only, as for `inbox_at`
    /// (crow#1819): after a crowd restart it counts from its persisted turn
    /// end.
    @MainActor
    public static func inputs(for session: Session, appState: AppState, heldPrompts: Set<UUID>) -> Inputs {
        let hook = appState.existingHookState(for: session.id)
        let runtime = session.agentRuntime == .sdk ? hook?.runtimeStatus : nil
        let parse = RuntimeSessionStatus.parseTimestamp
        let lastActive = lastActiveAt(createdAt: session.createdAt, [
            hook?.lastPromptAt,
            runtime?.workingSince.flatMap(parse),
            hook?.lastTopLevelStopAt,
            runtime?.latestRunCompletedAt.flatMap(parse),
            session.unsettledAt,
        ])
        let requestOpen = hook?.pendingNotification != nil || runtime?.pendingRequest != nil
        let working = hook?.activityState == .working || runtime?.workingSince != nil
            || runtime?.backgroundTasks.isEmpty == false
        let queued = session.agentQueue.map { !$0.entries.isEmpty } ?? false
        let prOpen: Bool = {
            guard appState.links(for: session.id).contains(where: { $0.linkType == .pr }) else { return false }
            // No status yet reads as open: auto-settle waits rather than
            // guesses.
            return appState.prStatus[session.id]?.isOpen ?? true
        }()
        return Inputs(
            session: session, lastActiveAt: lastActive, requestOpen: requestOpen, working: working,
            promptHeld: heldPrompts.contains(session.id) || queued, prOpen: prOpen)
    }

    // MARK: - JSON

    /// `settled_at` (when it was settled, null when it isn't), `unsettled_at`
    /// (when it last came back) and `auto_settle` (false once `crow
    /// set-auto-settle off`), shared by `list-sessions` and `get-session`.
    /// ISO 8601 in UTC with milliseconds, as `inbox_at`.
    public static func fields(for session: Session) -> [String: JSONValue] {
        [
            "settled_at": session.settledAt.map(SessionInboxTime.field) ?? .null,
            "unsettled_at": session.unsettledAt.map(SessionInboxTime.field) ?? .null,
            "auto_settle": .bool(!session.autoSettleDisabled),
        ]
    }
}
