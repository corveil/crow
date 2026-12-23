import CrowCore
import CrowIPC
import CrowProvider
import Foundation

/// Second PRs (crow#1833, behind the `threads.children` trial flag): an open
/// PR a live work session opened but no session watches.
///
/// Crow's automation follows one PR per session (#946). A second PR gets
/// `add-link --type pr`'s skip, so its agent links it as `custom`, or leaves
/// it on a branch in another of the session's worktrees, and every watcher
/// misses it. The PR-link pass works these out on each poll from the
/// viewer's open PRs it already fetched (no new `gh` calls) and offers each
/// to its session as a child (`crow spawn-child --pr`).
///
/// An open PR is a **second PR** of a live work session S when it isn't from
/// a fork, no live session holds it as its `pr` link (S included), S hasn't
/// dismissed it, and at least one of these holds:
/// - S has a primary `custom` link to it;
/// - its head branch is checked out in one of S's worktrees other than the
///   primary, in the PR's repo;
/// - S ran `add-link --type pr` with its URL and got the skip.
/// A secondary (captured) link alone doesn't count: an agent that mentions a
/// PR doesn't own it.
public enum SecondPROffers {
    /// What detection needs of a viewer PR: the slice of `PRRecord` it reads,
    /// so tests can build one without the whole record.
    public struct OpenPR: Sendable, Equatable {
        public var url: String
        public var number: Int
        /// `owner/repo`.
        public var repo: String
        public var branch: String
        public var state: String
        public var isCrossRepository: Bool

        public init(url: String, number: Int, repo: String, branch: String, state: String, isCrossRepository: Bool) {
            self.url = url
            self.number = number
            self.repo = repo
            self.branch = branch
            self.state = state
            self.isCrossRepository = isCrossRepository
        }

        public init(_ record: PRRecord) {
            self.init(
                url: record.url, number: record.number, repo: record.repoNameWithOwner, branch: record.headRefName,
                state: record.state, isCrossRepository: record.isCrossRepository)
        }
    }

    /// The PR key every comparison uses: ``ChildSpawn/prKey(_:)``'s
    /// lowercased `owner/repo#number`, so two spellings of one PR match.
    public static func key(_ url: String) -> String? { ChildSpawn.prKey(url) }

    /// Every open offer, per session. Pure.
    ///
    /// - Parameters:
    ///   - links: every session's links, primary and secondary
    ///     (`AppState.links`); only primary ones count.
    ///   - repoSlug: a worktree's `owner/repo`, from its git remote. Asked
    ///     only for a non-primary worktree whose branch is the head of an
    ///     open PR, so the poll pays for it only when a PR could match.
    ///   - previous: the last poll's offers, whose `since` an offer keeps.
    public static func detect(
        sessions: [Session],
        links: [UUID: [SessionLink]],
        worktrees: [UUID: [SessionWorktree]],
        openPRs: [OpenPR],
        previous: [UUID: [SessionPROffer]] = [:],
        now: Date = Date(),
        repoSlug: (SessionWorktree) -> String
    ) -> [UUID: [SessionPROffer]] {
        // Open, same-repository PRs, once each, in the payload's order.
        var candidates: [(key: String, pr: OpenPR)] = []
        var seen: Set<String> = []
        for pr in openPRs where pr.state == "OPEN" && !pr.isCrossRepository {
            guard let key = key(pr.url), seen.insert(key).inserted else { continue }
            candidates.append((key, pr))
        }
        guard !candidates.isEmpty else { return [:] }
        let branches = Set(candidates.map(\.pr.branch))

        // PRs some live session holds as its `pr` link: the automations
        // already watch those.
        var held: Set<String> = []
        for session in sessions where ChildSpawn.isLive(session) {
            for link in links[session.id] ?? [] where link.linkType == .pr && !link.isSecondary {
                if let key = key(link.url) { held.insert(key) }
            }
        }

        var out: [UUID: [SessionPROffer]] = [:]
        for session in sessions where session.kind == .work && ChildSpawn.isLive(session) {
            let primaryLinks = (links[session.id] ?? []).filter { !$0.isSecondary }
            let customKeys = Set(primaryLinks.filter { $0.linkType == .custom }.compactMap { key($0.url) })
            let skipKeys = Set(session.prLinkSkips.compactMap { key($0) })
            let dismissed = Set(session.prOfferDismissals)

            let wts = worktrees[session.id] ?? []
            let primary = wts.first(where: { $0.isPrimary }) ?? wts.first
            // Non-primary worktrees on a branch some open PR has, with their
            // repo; the slug is read only for those.
            let others: [(branch: String, repo: String)] = wts
                .filter { $0.id != primary?.id && !$0.branch.isEmpty && branches.contains($0.branch) }
                .map { ($0.branch, repoSlug($0).lowercased()) }

            var offers: [SessionPROffer] = []
            for (key, pr) in candidates {
                guard !held.contains(key), !dismissed.contains(key) else { continue }
                var reasons: [SessionPROffer.Reason] = []
                if customKeys.contains(key) { reasons.append(.customLink) }
                if others.contains(where: { $0.branch == pr.branch && $0.repo == pr.repo.lowercased() }) {
                    reasons.append(.worktree)
                }
                if skipKeys.contains(key) { reasons.append(.addLinkSkip) }
                guard !reasons.isEmpty else { continue }
                let since = previous[session.id]?.first(where: { Self.key($0.url) == key })?.since ?? now
                offers.append(SessionPROffer(
                    sessionID: session.id, url: pr.url, number: pr.number, repo: pr.repo, branch: pr.branch,
                    reasons: reasons, since: since))
            }
            if !offers.isEmpty { out[session.id] = offers }
        }
        return out
    }

    /// The offers in `current` that `previous` didn't have, by session and
    /// PR key. For the log line and auto-adopt.
    public static func added(
        _ current: [UUID: [SessionPROffer]], since previous: [UUID: [SessionPROffer]]
    ) -> [SessionPROffer] {
        current.values.flatMap { $0 }.filter { offer in
            let k = key(offer.url)
            return !(previous[offer.sessionID] ?? []).contains { key($0.url) == k }
        }.sorted { ($0.since, $0.url) < ($1.since, $1.url) }
    }

    /// One offer as `list-sessions`' `pr_offers` and `pr-offer-list` give it.
    public static func json(_ offer: SessionPROffer) -> JSONValue {
        .object([
            "url": .string(offer.url),
            "number": .int(offer.number),
            "repo": .string(offer.repo),
            "branch": .string(offer.branch),
            "reasons": .array(offer.reasons.map { .string($0.rawValue) }),
            "since": .string(ISO8601DateFormatter().string(from: offer.since)),
            "headline": .string(offer.headline),
        ])
    }
}
