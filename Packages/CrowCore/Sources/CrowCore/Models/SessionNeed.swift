import Foundation

// What a session needs the operator for, and which of the sidebar's four
// sections that puts it in (crow#1987). crowd works both out once, in
// `SessionNeeds` (CrowEngine); the sidebar, the Inbox, the CLI, MCP and the
// snooze rules all read that one answer.

/// One reason a session waits on the operator. Raw values are the `kind` of a
/// `needs_you` entry on `list-sessions` and `get-session` rows.
public enum SessionNeedKind: String, Codable, Sendable, CaseIterable {
    /// The agent asked a question.
    case question
    /// The agent waits for an approval.
    case approval
    /// The agent has a plan to approve.
    case plan
    /// The agent raised something else, such as a lost state bridge.
    case attention
    /// The agent's last run or turn failed.
    case runFailed = "run_failed"
    /// The agent isn't running.
    case agentExited = "agent_exited"
    /// A review ended without a verdict (crow#1921).
    case reviewFailed = "review_failed"
    /// An approved PR set to Ask me waits for Ship or Hold (crow#1977).
    case mergeAsk = "merge_ask"
    /// Crow gave up merging the PR.
    case mergeBlocked = "merge_blocked"
    /// Crow gave up rebasing the PR's branch.
    case rebaseStuck = "rebase_stuck"
    /// Crow stopped prompting the agent about its review (crow#1919).
    case reviewStopped = "review_stopped"
    /// It opened a second PR that no session watches (crow#1833).
    case secondPR = "second_pr"
    /// The release it works on waits for the operator (crow#2017).
    case release

    /// Why a snooze ends when this one appears after it began, for the kinds
    /// a snooze compares with what was already there. Nil for the kinds
    /// `SessionSnooze.wakeReason` times itself, and for a review's failure,
    /// which completes the review and so ends its snooze.
    public var baselineWake: SnoozeWakeReason? {
        switch self {
        case .question, .approval, .plan, .runFailed, .reviewFailed: nil
        case .attention: .attention
        case .agentExited: .agentExited
        case .mergeAsk: .mergeAsk
        case .mergeBlocked: .mergeBlocked
        case .rebaseStuck: .rebaseStuck
        case .reviewStopped: .reviewStopped
        case .secondPR: .secondPR
        case .release: .release
        }
    }
}

/// `Session.snoozeKnownNeeds` is stored under these words.
extension SessionNeedKind: CodingKeyRepresentable {}

/// A reason with its words and, when Crow knows it, since when.
public struct SessionNeed: Sendable, Equatable {
    public var kind: SessionNeedKind
    /// One sentence for a person.
    public var message: String
    public var since: Date?
    /// What tells this need from another of its kind, for a snooze
    /// (``SessionSnooze/newNeed(known:needs:unsettled:)``): each second PR's
    /// URL, or why the merge is blocked. The same after a crowd restart. Empty
    /// for a kind that is only so or not so, such as an agent that exited.
    public var ids: [String]

    public init(_ kind: SessionNeedKind, message: String, since: Date? = nil, ids: [String] = []) {
        self.kind = kind
        self.message = message
        self.since = since
        self.ids = ids
    }
}

/// A release that waits on the operator (crow#2017).
public struct ReleaseWait: Sendable, Equatable {
    /// The session that works on it. It can be over, or gone.
    public var session: UUID?
    /// Its `ids` tell this release and what it waits for from another.
    public var need: SessionNeed
    /// Other releases may wait for this one, and only its card frees them
    /// (crow#2019), or a check days after its deploy needs the operator
    /// (crow#2021). It is shown also when its session is over or gone.
    public var holdsLane: Bool

    public init(session: UUID?, need: SessionNeed, holdsLane: Bool = false) {
        self.session = session
        self.need = need
        self.holdsLane = holdsLane
    }
}

/// The four places a session can be (crow#1987). Raw values are the `state`
/// field's words. `status` stays what it was: this is what the sidebar shows.
public enum SessionState: String, Codable, Sendable, CaseIterable {
    /// Something waits on the operator.
    case needsYou = "needs_you"
    /// Every other open session, idle ones included.
    case working
    /// Set aside: snoozed, by the operator or after a week idle.
    case later
    /// Completed or archived.
    case done

    public static func of(_ session: Session, needs: [SessionNeed]) -> SessionState {
        // A completed session can still need the operator: a review that failed,
        // or a release that others wait for.
        if !SessionSnooze.isOpen(session) { return needs.isEmpty ? .done : .needsYou }
        if session.isSnoozed { return .later }
        return needs.isEmpty ? .working : .needsYou
    }
}
