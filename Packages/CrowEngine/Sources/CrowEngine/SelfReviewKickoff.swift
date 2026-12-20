import Foundation
import CrowCore
import CrowProvider

/// Which of the viewer's own PRs need a self-review started (CROW-1767).
///
/// The review auto-kickoff only sees `review-requested:@me`, and GitHub never
/// lists your own PR there, so a repo that merges without review
/// (``WorkspaceInfo/mergeWithoutReviewRepos``) had nothing reviewing its PRs
/// at all. For a repo a workspace lists in ``WorkspaceInfo/selfReviewRepos``,
/// the daemon starts a review of each new head of the PRs its own work
/// sessions opened, through the same `AutoReviewKickoffQueue` dedup and
/// `createReviewSession` round logic as a requested review. It adds no review
/// request: the review posts as a self-review (CROW-1766).
///
/// Pure, so the filter is testable without a daemon.
public enum SelfReviewKickoff {
    public struct Candidate: Equatable, Sendable {
        /// The same id a `ReviewRequest` for this PR carries
        /// (`github:owner/repo#N`), so a requested review and a self-review
        /// of one head share a dedup fingerprint.
        public let id: String
        public let url: String
        public let repo: String
        public let headRefOid: String
        /// The PR's label names, so crowd can tell a PR whose review round
        /// budget is spent without fetching it (crow#1816).
        public let labels: [String]

        public init(id: String, url: String, repo: String, headRefOid: String, labels: [String] = []) {
            self.id = id
            self.url = url
            self.repo = repo
            self.headRefOid = headRefOid
            self.labels = labels
        }
    }

    /// The PRs to start a self-review of.
    ///
    /// - Parameters:
    ///   - viewerPRs: the viewer-PR query's records (`viewer.pullRequests`).
    ///     That query lists only PRs the `gh` viewer wrote, which is what
    ///     makes this a *self*-review. Never pass the stale-PR query's records
    ///     here: those include other people's PRs.
    ///   - workSessionPRURLs: the `.pr` links of live work sessions. A PR you
    ///     opened outside Crow is not reviewed.
    ///   - selfReviews: the repo opt-in, `AppConfig.selfReviews(repoSlug:)`.
    ///
    /// A PR qualifies when it is open, not a draft, on GitHub, has a known
    /// head, belongs to a live work session, sits in an opted-in repo, and
    /// its head has no `crow/review` verdict yet. A `passing` or `failing`
    /// status means this head was already reviewed: skipping it keeps a daemon
    /// restart, which forgets the queue's in-memory dedup, from reviewing it
    /// again. `missing` and `pending` (a review that may have died) go to
    /// `createReviewSession`, which reuses a live round on the same head.
    public static func candidates(
        viewerPRs: [PRRecord],
        workSessionPRURLs: Set<String>,
        selfReviews: (String) -> Bool
    ) -> [Candidate] {
        var seen: Set<String> = []
        return viewerPRs.compactMap { pr in
            guard pr.state == "OPEN", !pr.isDraft, !pr.headRefOid.isEmpty,
                  workSessionPRURLs.contains(pr.url),
                  pr.selfReviewState == .missing || pr.selfReviewState == .pending,
                  let parsed = gitHubPR(url: pr.url) else { return nil }
            let repo = pr.repoNameWithOwner.isEmpty ? parsed.repo : pr.repoNameWithOwner
            guard selfReviews(repo), seen.insert(pr.url).inserted else { return nil }
            return Candidate(
                id: "github:\(repo)#\(parsed.number)", url: pr.url, repo: repo, headRefOid: pr.headRefOid,
                labels: pr.labels.map(\.name))
        }
    }

    /// The `.pr` link URLs of the sessions whose PRs may be self-reviewed:
    /// live work sessions. Review, job and Manager sessions don't count, and
    /// neither do completed or archived ones.
    public static func workSessionPRURLs(sessions: [Session], links: (UUID) -> [SessionLink]) -> Set<String> {
        var urls: Set<String> = []
        for session in sessions
        where session.kind == .work
            && session.status != .completed && session.status != .archived {
            for link in links(session.id) where link.linkType == .pr {
                urls.insert(link.url)
            }
        }
        return urls
    }

    /// `owner/repo` and the number of a GitHub `https://<host>/owner/repo/pull/N`
    /// URL, or `nil` for anything else (a GitLab MR, say): a self-review posts
    /// through `gh`. The host isn't checked, so GitHub Enterprise counts.
    static func gitHubPR(url: String) -> (repo: String, number: Int)? {
        guard let parsed = URL(string: url), parsed.host != nil else { return nil }
        let parts = parsed.path.split(separator: "/")
        guard parts.count == 4, parts[2] == "pull", let number = Int(parts[3]) else { return nil }
        return ("\(parts[0])/\(parts[1])", number)
    }
}
