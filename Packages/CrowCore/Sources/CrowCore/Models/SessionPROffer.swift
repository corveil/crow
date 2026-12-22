import Foundation

/// An open pull request that a live work session opened but no session
/// watches, offered to that session as a child (crow#1833, behind the
/// `threads.children` trial flag).
///
/// Crow's automation follows one PR per session (#946). When a session opens
/// a second one, the agent can't link it as `pr` (`add-link` skips it), so it
/// links it as `custom`, or leaves it on a branch in another worktree, and
/// nothing watches it. crowd's PR-link pass finds such a PR on each poll and
/// offers it: the parent's Inbox card "PR #N in owner/repo isn't watched",
/// with Spawn a child (`crow spawn-child --pr <url>`) and Not separate work
/// (`crow pr-offer dismiss`). Offers are worked out again on every poll from
/// the viewer's open PRs, so they live in memory (`AppState.prOffers`); only
/// what the session did (``Session/prLinkSkips``) and what the operator
/// dismissed (``Session/prOfferDismissals``) is stored.
public struct SessionPROffer: Codable, Sendable, Equatable, Hashable {
    /// Why the PR counts as this session's second PR. A captured (secondary)
    /// link alone never does: an agent that only mentions a PR doesn't own it.
    public enum Reason: String, Codable, Sendable, CaseIterable {
        /// The session has a primary `custom` link to it.
        case customLink = "custom_link"
        /// Its head branch is checked out in one of the session's worktrees
        /// other than the primary.
        case worktree
        /// The session ran `add-link --type pr` with its URL and got the
        /// `session_has_pr` skip.
        case addLinkSkip = "add_link_skip"
    }

    public var sessionID: UUID
    /// The PR's URL as GitHub gives it.
    public var url: String
    public var number: Int
    /// `owner/repo`.
    public var repo: String
    /// The PR's head branch.
    public var branch: String
    /// Every reason that holds, in ``Reason/allCases`` order.
    public var reasons: [Reason]
    /// When crowd first offered it (this run of crowd).
    public var since: Date

    public init(
        sessionID: UUID, url: String, number: Int, repo: String, branch: String, reasons: [Reason], since: Date
    ) {
        self.sessionID = sessionID
        self.url = url
        self.number = number
        self.repo = repo
        self.branch = branch
        self.reasons = reasons
        self.since = since
    }

    /// The Inbox card's line.
    public var headline: String { "PR #\(number) in \(repo) isn't watched. Give it its own session?" }
}

extension Session {
    /// Most entries ``prLinkSkips`` and ``prOfferDismissals`` keep. Older ones
    /// drop off the front; a session with this many second PRs has a bigger
    /// problem than one forgotten skip.
    public static let prOfferListLimit = 50

    /// Append `value` to a bounded, duplicate-free list. Returns whether it
    /// changed.
    @discardableResult
    static func appendBounded(_ value: String, to list: inout [String]) -> Bool {
        guard !list.contains(value) else { return false }
        list.append(value)
        let overflow = list.count - prOfferListLimit
        if overflow > 0 { list.removeFirst(overflow) }
        return true
    }

    /// Record that `add-link --type pr` skipped `url` because the session
    /// already has a PR (crow#1833). Returns whether it was new.
    @discardableResult
    public mutating func recordPRLinkSkip(_ url: String) -> Bool {
        Self.appendBounded(url, to: &prLinkSkips)
    }

    /// Record that the operator said the PR `key` (``ChildSpawn/prKey``'s
    /// `owner/repo#number`) isn't separate work: it is never offered again
    /// for this session. Returns whether it was new.
    @discardableResult
    public mutating func dismissPROffer(key: String) -> Bool {
        Self.appendBounded(key, to: &prOfferDismissals)
    }
}
