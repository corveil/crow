import Foundation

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
    /// The head's `statusCheckRollup.state`: SUCCESS / FAILURE / PENDING / ERROR / EXPECTED / "".
    public var checksState: String
    public var headRefOid: String
    public var headRefName: String
    /// The merge methods the repository allows. Empty when not reported.
    public var allowedMergeMethods: Set<PRMergeMethod>

    public init(
        number: Int,
        url: String,
        state: String,
        isDraft: Bool = false,
        mergeable: String = "UNKNOWN",
        mergeStateStatus: String = "UNKNOWN",
        reviewDecision: String = "",
        checksState: String = "",
        headRefOid: String = "",
        headRefName: String = "",
        allowedMergeMethods: Set<PRMergeMethod> = []
    ) {
        self.number = number
        self.url = url
        self.state = state
        self.isDraft = isDraft
        self.mergeable = mergeable
        self.mergeStateStatus = mergeStateStatus
        self.reviewDecision = reviewDecision
        self.checksState = checksState
        self.headRefOid = headRefOid
        self.headRefName = headRefName
        self.allowedMergeMethods = allowedMergeMethods
    }
}
