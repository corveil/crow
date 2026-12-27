import Foundation

// Snoozing a session (crow#1828).
//
// A snoozed session is under Later in the sidebar (crow#1987) until its time
// comes, or until something that needs the operator happens after it was
// snoozed. Its SDK runner is parked as soon as the park guards
// allow (crow#1818), and the session keeps working: Crow's own prompts still
// reach it and don't end the snooze. This file holds the rules; crowd's
// `SessionSnoozeController` applies them every 30 s.

/// A PR event that may end a snooze early, chosen per snooze
/// (`crow snooze-session --wake-on`). Raw values are the CLI's and the
/// `snooze_wake_on` field's words.
public enum SnoozePRWake: String, Codable, Sendable, CaseIterable {
    /// A reviewer requests changes, or the PR's self-review does (its
    /// `crow/review` status turns failing).
    case review
    /// A check newly fails.
    case checks
    /// The PR is merged or closed.
    case closed

    /// `review,checks` (commas or spaces, any case) in the canonical order,
    /// each once. Nil when a word isn't one of ``allCases``.
    public static func parseList(_ raw: String) -> [SnoozePRWake]? {
        var picked = Set<SnoozePRWake>()
        let words = raw.split(whereSeparator: { $0 == "," || $0 == " " }).map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        for word in words where !word.isEmpty {
            guard let event = SnoozePRWake(rawValue: word) else { return nil }
            picked.insert(event)
        }
        return allCases.filter(picked.contains)
    }

    /// `list` in the canonical order, each once.
    public static func normalized(_ list: [SnoozePRWake]) -> [SnoozePRWake] {
        let picked = Set(list)
        return allCases.filter(picked.contains)
    }
}

/// Why a snooze ended on its own. Raw values are crowd's log words and the
/// `last_snooze_wake_reason` field's.
public enum SnoozeWakeReason: String, Codable, Sendable, CaseIterable {
    /// The time it was snoozed until passed.
    case timer
    /// The agent asked for an approval after the session was snoozed.
    case approval
    /// The agent asked a question after the session was snoozed.
    case question
    /// A run failed after the session was snoozed.
    case failedRun = "failed_run"
    /// The operator sent the session a message.
    case operatorMessage = "operator_message"
    /// Its PR got a change request, or its self-review asked for changes
    /// (`--wake-on review`).
    case review
    /// A check on its PR newly failed (`--wake-on checks`).
    case checks
    /// Its PR was merged or closed (`--wake-on closed`).
    case closed
    // The rest of what puts a session under Needs you (crow#1987,
    // `SessionNeedKind.baselineWake`).
    /// The agent raised something that is neither a question nor an approval.
    case attention
    /// The agent stopped running.
    case agentExited = "agent_exited"
    /// Its approved PR waits for Ship or Hold.
    case mergeAsk = "merge_ask"
    /// Crow gave up merging its PR.
    case mergeBlocked = "merge_blocked"
    /// Crow gave up rebasing its branch.
    case rebaseStuck = "rebase_stuck"
    /// Crow stopped prompting about its review.
    case reviewStopped = "review_stopped"
    /// It opened a second PR.
    case secondPR = "second_pr"
    /// The release it works on waits for the operator (crow#2017).
    case release

    /// What happened, for the log line and the sidebar's Woke pill.
    public var phrase: String {
        switch self {
        case .timer: "its snooze time came"
        case .approval: "the agent asked for an approval"
        case .question: "the agent asked a question"
        case .failedRun: "a run failed"
        case .operatorMessage: "you sent it a message"
        case .review: "its PR got a change request"
        case .checks: "a check on its PR failed"
        case .closed: "its PR was merged or closed"
        case .attention: "the agent raised something"
        case .agentExited: "the agent stopped running"
        case .mergeAsk: "its PR is approved and waits for you"
        case .mergeBlocked: "Crow can't merge its PR"
        case .rebaseStuck: "Crow can't rebase its branch"
        case .reviewStopped: "its review waits for you"
        case .secondPR: "it opened a second PR"
        case .release: "its release waits for you"
        }
    }
}

/// What a snoozed session's PR looked like at one check, for the PR wake
/// rules. Checks, the self-review and the PR's state wake on an edge between
/// two checks, so a PR that was already failing or closed when the session
/// was snoozed (or when crowd started) wakes nothing. A change request wakes
/// on its own time, against ``Session/snoozedAt``.
public struct SnoozePRSnapshot: Sendable, Equatable {
    public var headSha: String?
    public var checksFailing: Bool
    public var selfReviewFailing: Bool
    public var open: Bool
    public var lastChangesRequestedAt: Date?

    public init(
        headSha: String? = nil, checksFailing: Bool = false, selfReviewFailing: Bool = false, open: Bool = true,
        lastChangesRequestedAt: Date? = nil
    ) {
        self.headSha = headSha
        self.checksFailing = checksFailing
        self.selfReviewFailing = selfReviewFailing
        self.open = open
        self.lastChangesRequestedAt = lastChangesRequestedAt
    }

    public init(_ status: PRStatus) {
        self.init(
            headSha: status.headSha, checksFailing: status.checksPass == .failing,
            selfReviewFailing: status.selfReviewState == .failing,
            open: status.isOpen && !status.isMerged, lastChangesRequestedAt: status.lastChangesRequestedAt)
    }
}

/// The open request a snooze rule reads: an approval or a question, and when
/// it opened.
public struct SnoozeRequestSignal: Sendable, Equatable {
    public var isQuestion: Bool
    public var since: Date

    public init(isQuestion: Bool, since: Date) {
        self.isQuestion = isQuestion
        self.since = since
    }

    /// A terminal agent's pending hook notification as a request, or nil
    /// when it isn't one the operator answers. `permission_prompt` is an
    /// approval and `question` a question, as every agent's signal source
    /// sets them. Any other type isn't a request: Grok passes its raw
    /// `Notification` type through, idle-at-prompt included, and OpenCode
    /// sets `bridge_unavailable`. Those neither wake a snoozed session nor
    /// refuse a snooze, so a finished turn never reads as an approval.
    public init?(notificationType: String, since: Date) {
        switch notificationType {
        case "permission_prompt": self.init(isQuestion: false, since: since)
        case "question": self.init(isQuestion: true, since: since)
        default: return nil
        }
    }
}

/// The snooze rules (crow#1828).
public enum SessionSnooze {
    /// "Indefinitely": a snooze until `9999-12-31T23:59:59Z`, which only a
    /// wake event or `crow unsnooze-session` ends.
    public static let indefiniteUntil = Date(timeIntervalSince1970: 253_402_300_799)

    /// Whether `until` means "indefinitely": at or past the last second of
    /// 9999, to the second.
    public static func isIndefinite(_ until: Date) -> Bool {
        until.timeIntervalSince1970 >= indefiniteUntil.timeIntervalSince1970 - 1
    }

    /// How often crowd checks every snoozed session, browsers or not.
    public static let checkInterval: TimeInterval = 30

    /// A session snoozed again this soon after it woke counts as a "noise"
    /// wake in the trial's readout: the wake wasn't worth it.
    public static let noiseWindow: TimeInterval = 600

    /// Why `session` can't be snoozed until `until` now, nil when it can.
    /// The primary Manager never snoozes (every other path types into it), a
    /// completed or archived session has nothing to wait for, a pending
    /// approval must be answered first (it would block the agent out of
    /// sight), and the time must be ahead. A pending question doesn't
    /// refuse: snoozing it means "ask me later", and it stays open. Any
    /// other kind can be snoozed, job runs included ("any session kind but
    /// the primary Manager", crow#1828): a job run
    /// that completes while snoozed just leaves its snooze (`tick`).
    public static func refusal(
        _ session: Session, pendingApproval: Bool, until: Date, now: Date, primaryManagerID: UUID
    ) -> String? {
        if session.id == primaryManagerID {
            return "The primary Manager can't be snoozed: every other path types into it."
        }
        if !isOpen(session) {
            return "Session \(session.name) is \(session.status.rawValue): only an open session can be snoozed."
        }
        if pendingApproval {
            return "Session \(session.name)'s agent is waiting on an approval. Answer it first "
                + "(crow approve, or the session's view), then snooze it."
        }
        if until <= now {
            return "The time to snooze until has passed. Give one ahead of now."
        }
        return nil
    }

    /// Whether the session is open: not completed or archived. A snooze
    /// ends, without a wake, once its session isn't.
    public static func isOpen(_ session: Session) -> Bool {
        session.status != .completed && session.status != .archived
    }

    /// Why a snoozed session wakes now, nil while it sleeps on. Only events
    /// newer than ``Session/snoozedAt`` count, so a question already open
    /// when it was snoozed, or a run that failed before, wakes nothing. The
    /// first match wins: an approval, a question, a failed run, the PR events
    /// in ``Session/snoozeWakeOn``, then the timer. A finished run never
    /// wakes a session, so a long-running one doesn't wake itself.
    ///
    /// `request` is the open request the session names first, `failedRunAt`
    /// when its latest run ended if that run failed, and `previousPR` /
    /// `currentPR` its PR at the last check and now (nil when it has none,
    /// or none was seen yet).
    public static func wakeReason(
        _ session: Session, request: SnoozeRequestSignal?, failedRunAt: Date?,
        previousPR: SnoozePRSnapshot?, currentPR: SnoozePRSnapshot?, now: Date
    ) -> SnoozeWakeReason? {
        guard let until = session.snoozedUntil else { return nil }
        let since = session.snoozedAt ?? .distantPast
        if let request, request.since > since {
            return request.isQuestion ? .question : .approval
        }
        if let failedRunAt, failedRunAt > since { return .failedRun }
        if let pr = prWake(
            previous: previousPR, current: currentPR, wakeOn: session.snoozeWakeOn, snoozedAt: since) {
            return pr
        }
        if until <= now { return .timer }
        return nil
    }

    /// The PR event in `wakeOn` that happened between `previous` and
    /// `current`, nil for none. A change request counts when it is newer
    /// than `snoozedAt`; a failing check or self-review only when it newly
    /// fails (it wasn't failing, or it fails on a new head); and a close
    /// only when the PR was open at the last check.
    public static func prWake(
        previous: SnoozePRSnapshot?, current: SnoozePRSnapshot?, wakeOn: [SnoozePRWake], snoozedAt: Date
    ) -> SnoozeWakeReason? {
        guard let current, !wakeOn.isEmpty else { return nil }
        func newlyFailing(_ failing: (SnoozePRSnapshot) -> Bool) -> Bool {
            guard let previous, failing(current) else { return false }
            return !failing(previous) || (current.headSha != nil && previous.headSha != current.headSha)
        }
        if wakeOn.contains(.review) {
            if current.open, let at = current.lastChangesRequestedAt, at > snoozedAt { return .review }
            if current.open, newlyFailing(\.selfReviewFailing) { return .review }
        }
        if wakeOn.contains(.checks), current.open, newlyFailing(\.checksFailing) { return .checks }
        if wakeOn.contains(.closed), let previous, previous.open, !current.open { return .closed }
        return nil
    }

    // MARK: - What was already there

    /// How long after crowd starts a snooze compares nothing with
    /// ``Session/snoozeKnownNeeds``: until then PRs haven't been read and
    /// agents are still coming back, so a session can read as stopped, or as
    /// having nothing blocked, when neither is so. What takes longer than
    /// this to find out is `unsettled` in ``newNeed(known:needs:unsettled:)``.
    public static let needsSettle: TimeInterval = 300

    /// The first of `needs` that wasn't there when the session was snoozed,
    /// as a wake reason, and what to remember from here: a need that has gone
    /// is forgotten, so it wakes the session if it comes back. A session
    /// snoozed before Crow kept this (`known` nil) remembers what is there now,
    /// and wakes for nothing.
    ///
    /// Another need of a kind that was there is new, too, told by its
    /// `SessionNeed.ids`: a second PR beside the first, or a release that was
    /// slow and has now failed. A kind known without any is one Crow couldn't
    /// name when it was recorded, and takes the ones it finds first.
    ///
    /// `unsettled` are the kinds Crow can't rule out yet. One of them that
    /// isn't in `needs` hasn't gone: Crow restarted and hasn't found it again.
    /// It stays known, and counts as known when nothing was recorded.
    public static func newNeed(
        known: [SessionNeedKind: [String]]?, needs: [SessionNeed], unsettled: Set<SessionNeedKind> = []
    ) -> (wake: SnoozeWakeReason?, known: [SessionNeedKind: [String]]) {
        var kept: [SessionNeedKind: [String]] = [:]
        for need in needs where need.kind.baselineWake != nil { kept[need.kind, default: []] += need.ids }
        let fresh = known.flatMap { known in
            SessionNeedKind.allCases.first { kind in
                guard let ids = kept[kind] else { return false }
                guard let had = known[kind] else { return true }
                return !had.isEmpty && !Set(ids).isSubset(of: had)
            }
        }
        for kind in unsettled where kind.baselineWake != nil && kept[kind] == nil {
            kept[kind] = known == nil ? [] : known?[kind]
        }
        return (fresh?.baselineWake, kept)
    }

    // MARK: - A week idle

    /// How long a session sits idle before it moves to Later by itself
    /// (crow#1987, `sidebar.moveIdleToLater`).
    public static let idleLimit: TimeInterval = 7 * 86_400

    /// A duration for `crow snooze-session --for`: whole numbers with a unit,
    /// `s`, `m`, `h`, `d` or `w`, run together (`90m`, `3h`, `1h30m`, `2d`).
    /// Nil for anything else, or for no time at all.
    public static func parseDuration(_ raw: String) -> TimeInterval? {
        let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.isEmpty else { return nil }
        let units: [Character: TimeInterval] = ["s": 1, "m": 60, "h": 3600, "d": 86_400, "w": 604_800]
        var total: TimeInterval = 0
        var digits = ""
        for char in text {
            if char.isASCII, char.isNumber {
                digits.append(char)
            } else if let unit = units[char], let value = Int(digits) {
                total += TimeInterval(value) * unit
                digits = ""
            } else {
                return nil
            }
        }
        guard digits.isEmpty, total > 0 else { return nil }
        return total
    }
}
