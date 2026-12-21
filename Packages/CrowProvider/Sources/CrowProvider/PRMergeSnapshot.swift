import Foundation
import CrowCore

/// A repository merge method, as the host names it (CROW-1598).
public enum PRMergeMethod: String, Sendable, Equatable, CaseIterable {
    case squash
    case merge
    case rebase

    /// The `gh pr merge` flag that selects this method.
    public var ghFlag: String { "--\(rawValue)" }

    /// The method the operator's **Merge PR** click uses: squash when the
    /// repository allows it (Crow's long-standing default), otherwise a merge
    /// commit, otherwise a rebase. `nil` when the repository allows none, or
    /// when the set is empty because the host didn't report it.
    public static func preferred(from allowed: Set<PRMergeMethod>) -> PRMergeMethod? {
        [.squash, .merge, .rebase].first(where: allowed.contains)
    }
}

/// A fresh read of one PR's mergeability, fetched at the moment of a manual
/// merge rather than taken from the last board poll (CROW-1598). The fields
/// are the host's own strings, the same vocabulary as ``PRRecord``.
public struct PRMergeSnapshot: Sendable, Equatable {
    public var number: Int
    public var url: String
    /// OPEN / MERGED / CLOSED.
    public var state: String
    public var isDraft: Bool
    /// MERGEABLE / CONFLICTING / UNKNOWN.
    public var mergeable: String
    /// CLEAN / BEHIND / BLOCKED / DIRTY / DRAFT / HAS_HOOKS / UNKNOWN / UNSTABLE.
    public var mergeStateStatus: String
    /// APPROVED / CHANGES_REQUESTED / REVIEW_REQUIRED / "".
    public var reviewDecision: String
    /// The states of the PR's `latestReviews` (one per reviewer). A repo with
    /// no required reviewers leaves `reviewDecision` empty, and an approving
    /// latest review is then what counts, as on the board.
    public var latestReviewStates: [String]
    /// The commit each latest APPROVED review was given on, as on
    /// ``PRRecord/approvedCommitOids`` (crow#1817).
    public var approvedCommitOids: [String]
    /// The PR's `statusCheckRollup.state`: SUCCESS / FAILURE / PENDING / ERROR / EXPECTED / "".
    /// A FAILURE/ERROR that only superseded runs hold up reads SUCCESS, the
    /// same as `PRRecord.checksState` (CROW-1675).
    public var checksState: String
    public var headRefOid: String
    public var headRefName: String
    /// The merge methods the repository allows. Empty when not reported.
    public var allowedMergeMethods: Set<PRMergeMethod>

    // What the shared merge gate reads beyond the manual merge's own gates
    // (crow#1817, `crow merge-gate`), the same fields and meanings as on
    // ``PRRecord``. Defaults read as "not fetched".
    public var title: String
    /// The base repo's `owner/name`.
    public var repoNameWithOwner: String
    public var labels: [String]
    public var changesRequestedReviewerLogins: [String]
    public var pendingReviewerLogins: [String]
    public var hasPendingReviewRequest: Bool
    /// Both `latestReviews` and `reviewRequests` came back, so the reviewer
    /// lists above are authoritative.
    public var reviewsFetched: Bool
    /// The head's `crow/review` status (CROW-1767).
    public var selfReviewState: SelfReviewState
    /// The repo's "Allow auto-merge" setting; nil when not reported.
    public var repoAutoMergeAllowed: Bool?

    public init(
        number: Int,
        url: String,
        state: String,
        isDraft: Bool = false,
        mergeable: String = "UNKNOWN",
        mergeStateStatus: String = "UNKNOWN",
        reviewDecision: String = "",
        latestReviewStates: [String] = [],
        approvedCommitOids: [String] = [],
        checksState: String = "",
        headRefOid: String = "",
        headRefName: String = "",
        allowedMergeMethods: Set<PRMergeMethod> = [],
        title: String = "",
        repoNameWithOwner: String = "",
        labels: [String] = [],
        changesRequestedReviewerLogins: [String] = [],
        pendingReviewerLogins: [String] = [],
        hasPendingReviewRequest: Bool = false,
        reviewsFetched: Bool = false,
        selfReviewState: SelfReviewState = .missing,
        repoAutoMergeAllowed: Bool? = nil
    ) {
        self.number = number
        self.url = url
        self.state = state
        self.isDraft = isDraft
        self.mergeable = mergeable
        self.mergeStateStatus = mergeStateStatus
        self.reviewDecision = reviewDecision
        self.latestReviewStates = latestReviewStates
        self.approvedCommitOids = approvedCommitOids
        self.checksState = checksState
        self.headRefOid = headRefOid
        self.headRefName = headRefName
        self.allowedMergeMethods = allowedMergeMethods
        self.title = title
        self.repoNameWithOwner = repoNameWithOwner
        self.labels = labels
        self.changesRequestedReviewerLogins = changesRequestedReviewerLogins
        self.pendingReviewerLogins = pendingReviewerLogins
        self.hasPendingReviewRequest = hasPendingReviewRequest
        self.reviewsFetched = reviewsFetched
        self.selfReviewState = selfReviewState
        self.repoAutoMergeAllowed = repoAutoMergeAllowed
    }

    /// Whether `sha` looks like a commit SHA: 7–64 hex characters, full or
    /// abbreviated. Keeps a hostile or garbled value out of `gh`'s argv,
    /// where `--…` would read as a flag.
    public static func isCommitSha(_ sha: String) -> Bool {
        (7...64).contains(sha.count) && sha.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// Whether `expected`, the head the operator named, is this PR's head.
    /// An abbreviated SHA (7 or more hex characters, as GitHub and `git log
    /// --oneline` show them) matches as a prefix of `headRefOid`, case
    /// ignored. Anything that isn't a commit SHA never matches.
    public func headMatches(_ expected: String) -> Bool {
        let expected = expected.lowercased()
        guard Self.isCommitSha(expected), !headRefOid.isEmpty else { return false }
        return headRefOid.lowercased().hasPrefix(expected)
    }
}
