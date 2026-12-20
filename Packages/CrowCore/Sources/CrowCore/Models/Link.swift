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
    /// The review rounds Crow has started on this PR (crow#1816). Only ever
    /// set on a `.pr` link: the owning work session's and each review
    /// session's. Kept in `store.json`, like ``autoRebaseConflictHandoff``, so
    /// a `crowd` restart can't reset the round budget. Optional so older
    /// `store.json` files still decode.
    public var reviewRounds: ReviewRoundLedger?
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
        reviewRounds: ReviewRoundLedger? = nil,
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
        self.reviewRounds = reviewRounds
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
