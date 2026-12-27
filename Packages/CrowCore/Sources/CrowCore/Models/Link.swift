import Foundation

/// A link (issue, PR, repo) associated with a session.
///
/// A link is primary unless `role` says `secondary` (crow#1757). Controllers
/// read links through `AppState.links(for:)`, which returns primary links
/// only, so a secondary link never drives status, a ticket, a PR, auto-merge
/// or auto-rebase.
public struct SessionLink: Identifiable, Codable, Sendable {
    public let id: UUID
    public var sessionID: UUID
    public var label: String
    public var url: String
    public var linkType: LinkType
    /// The auto-rebase watcher's record of the merge-conflict prompts it has
    /// already sent for this PR (CROW-1453). Only ever set on a `.pr` link.
    /// It lives here, in `store.json`, rather than in the watcher's memory so
    /// a `crowd` restart, or a board poll that happens to omit this PR, can't
    /// make the watcher forget a hand-off and type the same prompt again.
    /// Optional so older `store.json` files still decode.
    public var autoRebaseConflictHandoff: AutoRebaseConflictHandoff?
    /// The auto-rebase watcher's record that it asked the session's agent to
    /// run `/crow-catch-up` on this PR's head instead of rebasing it
    /// (crow#1811). Only ever set on a `.pr` link, and kept in `store.json`
    /// for the same reason as `autoRebaseConflictHandoff`: a restart must not
    /// send the same hand-off again. Optional so older files still decode.
    public var autoRebaseModernizeHandoff: AutoRebaseModernizeHandoff?
    /// The review rounds Crow has started on this PR (crow#1816). Only ever
    /// set on a `.pr` link: the owning work session's and each review
    /// session's. Kept in `store.json`, like ``autoRebaseConflictHandoff``, so
    /// a `crowd` restart can't reset the count. Optional so older
    /// `store.json` files still decode.
    public var reviewRounds: ReviewRoundLedger?
    /// The prompts Crow has sent about this PR's latest "changes requested"
    /// review (crow#1919). Only ever set on a `.pr` link, and kept in
    /// `store.json` so a `crowd` restart can't start the count again. Optional
    /// so older `store.json` files still decode.
    public var changesRequestedPrompts: ChangesRequestedPrompts?
    /// `secondary` for a page the session produced or pointed at (crow#1757).
    /// Nil means primary, which is what every link stored before then is.
    public var role: LinkRole?
    /// A secondary link the operator pinned to the front of the Artifacts
    /// strip. Nil means not pinned.
    public var pinned: Bool?
    /// A secondary link the operator removed from the Artifacts strip. It is
    /// kept, hidden, so the same URL posted again isn't captured again.
    public var hidden: Bool?

    public init(
        id: UUID = UUID(),
        sessionID: UUID,
        label: String,
        url: String,
        linkType: LinkType,
        autoRebaseConflictHandoff: AutoRebaseConflictHandoff? = nil,
        autoRebaseModernizeHandoff: AutoRebaseModernizeHandoff? = nil,
        reviewRounds: ReviewRoundLedger? = nil,
        changesRequestedPrompts: ChangesRequestedPrompts? = nil,
        role: LinkRole? = nil,
        pinned: Bool? = nil,
        hidden: Bool? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.label = label
        self.url = url
        self.linkType = linkType
        self.autoRebaseConflictHandoff = autoRebaseConflictHandoff
        self.autoRebaseModernizeHandoff = autoRebaseModernizeHandoff
        self.reviewRounds = reviewRounds
        self.changesRequestedPrompts = changesRequestedPrompts
        self.role = role
        self.pinned = pinned
        self.hidden = hidden
    }

    /// The link's role, with a missing one read as primary.
    public var effectiveRole: LinkRole { role ?? .primary }
    /// Whether this is a page the session produced or pointed at (crow#1757).
    public var isSecondary: Bool { role == .secondary }
    public var isPinned: Bool { pinned == true }
    public var isHidden: Bool { hidden == true }
}

/// How many times Crow has prompted an agent about one "changes requested"
/// review (crow#1919).
///
/// The record is per review submission, told apart by when it was submitted:
/// a later review starts the count again. An earlier one doesn't. It shows up
/// when the latest review is dismissed, and it is no new request.
public struct ChangesRequestedPrompts: Codable, Sendable, Equatable {
    /// The prompts one review submission gets: the first, and one retry for an
    /// agent that stalled on it.
    public static let limit = 2

    /// When the review was submitted (`PRStatus.lastChangesRequestedAt`).
    public var reviewedAt: Date
    /// Prompts the agent was given for it, sent or held.
    public var prompts: Int
    /// When the last of them was given.
    public var lastPromptAt: Date
    /// Whether the operator was told that Crow stopped prompting.
    public var operatorNotified: Bool

    public init(reviewedAt: Date, prompts: Int, lastPromptAt: Date, operatorNotified: Bool = false) {
        self.reviewedAt = reviewedAt
        self.prompts = prompts
        self.lastPromptAt = lastPromptAt
        self.operatorNotified = operatorNotified
    }

    /// Whether the record already covers a review submitted at `date`. Whole
    /// seconds, which is what `store.json` keeps.
    public func covers(reviewAt date: Date) -> Bool {
        date.timeIntervalSince1970.rounded(.down) <= reviewedAt.timeIntervalSince1970.rounded(.down)
    }

    /// The record after one more prompt, about the review submitted at `date`.
    public static func adding(
        promptAt now: Date, forReviewAt date: Date, to record: ChangesRequestedPrompts?
    ) -> ChangesRequestedPrompts {
        guard var record, record.covers(reviewAt: date) else {
            return ChangesRequestedPrompts(reviewedAt: date, prompts: 1, lastPromptAt: now)
        }
        record.prompts += 1
        record.lastPromptAt = now
        return record
    }

    /// The record with one prompt taken off, for one that never reached the
    /// agent. Nil when the record is about a later review than `date`'s, or
    /// counts none. `lastPromptAt` stays, so the cooldown still holds.
    public func removingPrompt(forReviewAt date: Date) -> ChangesRequestedPrompts? {
        guard prompts > 0, Int(date.timeIntervalSince1970) >= Int(reviewedAt.timeIntervalSince1970) else { return nil }
        var record = self
        record.prompts -= 1
        return record
    }
}

/// Crow stopped prompting a session about a "changes requested" review its
/// agent left as it was, so the session waits on the operator (crow#1919).
public struct ReviewPromptStop: Sendable, Equatable {
    /// The daemon's own sentence, shown verbatim.
    public var message: String
    /// When the last prompt went out.
    public var since: Date

    public init(message: String, since: Date) {
        self.message = message
        self.since = since
    }
}

/// An Ask me session's PR is approved, so it waits for the operator to choose
/// Ship or Hold (crow#1977).
public struct MergeAsk: Sendable, Equatable {
    /// The daemon's own sentence, shown verbatim.
    public var message: String
    public var prURL: String
    public var prNumber: Int
    /// When crowd first saw it waiting. In memory, so a restart starts it again.
    public var since: Date

    public init(message: String, prURL: String, prNumber: Int, since: Date) {
        self.message = message
        self.prURL = prURL
        self.prNumber = prNumber
        self.since = since
    }
}

/// How many times the auto-rebase watcher has handed one PR head's merge
/// conflicts to the session's agent (CROW-1453).
///
/// The record is per head commit: a record for an older `headRefOid` means
/// nothing for the current one, so pushing a new head starts the count again.
/// Crow clears it when the PR merges or closes, when the operator clicks
/// **Rebase & Fix Conflicts**, and when the auto-rebase setting is turned off.
public struct AutoRebaseConflictHandoff: Codable, Sendable, Equatable {
    /// The PR head commit the prompts were about.
    public var headRefOid: String
    /// Conflict prompts sent to the agent for `headRefOid`.
    public var prompts: Int

    public init(headRefOid: String, prompts: Int) {
        self.headRefOid = headRefOid
        self.prompts = prompts
    }

    /// Prompts already sent for `headRefOid`: the stored count when the record
    /// is about that head, and zero otherwise.
    public func prompts(forHead headRefOid: String) -> Int {
        self.headRefOid == headRefOid ? prompts : 0
    }
}

/// The auto-rebase watcher handed one PR head to `/crow-catch-up` instead of
/// rebasing it (crow#1811), because the head had gone longer than
/// `AutoRespondSettings.modernizeAfterDays` without its base's newer commits.
///
/// One hand-off per PR, until the branch is up to date:
/// - While the record names the current head, auto-rebase leaves the PR
///   alone, so a REWORK or CLOSE verdict (which pushes nothing) isn't followed
///   by the mechanical rebase it argued against.
/// - Once the agent was asked (`promptSent`), a later head is the answer: a
///   MODERNIZE push, or work pushed after REWORK. Auto-rebase updates it
///   normally and doesn't ask again.
/// - A prompt that is only held (the agent exited, or is at its usage limit)
///   lives in memory. If it is lost before it reaches the agent, the record is
///   dropped and the head is handed off again.
///
/// Crow clears it when the branch is brought up to date, when the PR merges or
/// closes, and when the auto-rebase setting or the modernize check is turned
/// off.
public struct AutoRebaseModernizeHandoff: Codable, Sendable, Equatable {
    /// The PR head commit the hand-off was about.
    public var headRefOid: String
    /// When the base started moving on without that head: the commit date of
    /// the oldest commit on the base the head didn't have.
    public var baseBehindSince: Date
    /// When Crow handed it off.
    public var handedOffAt: Date
    /// Whether the prompt reached the agent. False while it is held for an
    /// agent that can't take it yet.
    public var promptSent: Bool

    public init(headRefOid: String, baseBehindSince: Date, handedOffAt: Date, promptSent: Bool = true) {
        self.headRefOid = headRefOid
        self.baseBehindSince = baseBehindSince
        self.handedOffAt = handedOffAt
        self.promptSent = promptSent
    }

    private enum CodingKeys: String, CodingKey {
        case headRefOid, baseBehindSince, handedOffAt, promptSent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        headRefOid = try c.decode(String.self, forKey: .headRefOid)
        baseBehindSince = try c.decode(Date.self, forKey: .baseBehindSince)
        handedOffAt = try c.decode(Date.self, forKey: .handedOffAt)
        // Absent means sent: a record that says nothing about delivery must
        // not be read as a lost prompt and sent again.
        promptSent = try c.decodeIfPresent(Bool.self, forKey: .promptSent) ?? true
    }
}
