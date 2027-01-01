import Foundation
import CrowCore
import CrowProvider

// MARK: - The merge gate (crow#1817)
//
// One written answer to "may this PR merge now, and if not, why?". Before it,
// the rule lived in three places that each restated it: the auto-merge
// watcher's direct-merge gates (`AutoMergePolicy`), the operator's Merge PR
// action (`ManualMergePolicy`) and the CI queue's readiness (`CIQueuePolicy`).
// They now all ask the review half here, each with its own `MergeGateRules`,
// and all follow the repo's merge-without-review and self-review lists.
// `crow merge-gate --pr <url>` prints the whole gate, and the watcher holds
// every merge it makes on it.
//
// Pure: facts in, reasons out. Callers read the PR and the repo's lists.

/// What the merge gate reads about one PR, in the host's own vocabulary (the
/// same strings as ``PRRecord`` and ``PRMergeSnapshot``).
public struct MergeGateFacts: Sendable, Equatable {
    public var number: Int
    /// OPEN / MERGED / CLOSED.
    public var state: String
    public var isDraft: Bool
    /// MERGEABLE / CONFLICTING / UNKNOWN.
    public var mergeable: String
    /// CLEAN / BEHIND / BLOCKED / DIRTY / DRAFT / HAS_HOOKS / UNKNOWN / UNSTABLE.
    public var mergeStateStatus: String
    /// SUCCESS / FAILURE / PENDING / ERROR / EXPECTED, or "" when no check
    /// ever reported.
    public var checksState: String
    /// APPROVED / CHANGES_REQUESTED / REVIEW_REQUIRED / "".
    public var reviewDecision: String
    public var latestReviewStates: [String]
    /// The PR's head commit, and the commit each latest APPROVED review was
    /// given on (crow#1817): the unattended approval rule counts only an
    /// approval of the head.
    public var headRefOid: String
    public var approvedCommitOids: [String]
    /// Whether the per-reviewer reads below were fetched at all. When they
    /// weren't, empty lists mean "not read", never "nobody objected".
    public var reviewsFetched: Bool
    public var changesRequestedReviewerLogins: [String]
    public var pendingReviewerLogins: [String]
    public var hasPendingReviewRequest: Bool
    public var selfReviewState: SelfReviewState
    public var labels: [String]

    public init(
        number: Int = 0, state: String = "OPEN", isDraft: Bool = false, mergeable: String = "MERGEABLE",
        mergeStateStatus: String = "CLEAN", checksState: String = "SUCCESS", reviewDecision: String = "",
        latestReviewStates: [String] = [], headRefOid: String = "", approvedCommitOids: [String] = [],
        reviewsFetched: Bool = false,
        changesRequestedReviewerLogins: [String] = [], pendingReviewerLogins: [String] = [],
        hasPendingReviewRequest: Bool = false, selfReviewState: SelfReviewState = .missing,
        labels: [String] = []
    ) {
        self.number = number
        self.state = state
        self.isDraft = isDraft
        self.mergeable = mergeable
        self.mergeStateStatus = mergeStateStatus
        self.checksState = checksState
        self.reviewDecision = reviewDecision
        self.latestReviewStates = latestReviewStates
        self.headRefOid = headRefOid
        self.approvedCommitOids = approvedCommitOids
        self.reviewsFetched = reviewsFetched
        self.changesRequestedReviewerLogins = changesRequestedReviewerLogins
        self.pendingReviewerLogins = pendingReviewerLogins
        self.hasPendingReviewRequest = hasPendingReviewRequest
        self.selfReviewState = selfReviewState
        self.labels = labels
    }

    /// A board-poll record.
    public init(_ pr: PRRecord) {
        self.init(
            number: pr.number, state: pr.state, isDraft: pr.isDraft, mergeable: pr.mergeable,
            mergeStateStatus: pr.mergeStateStatus, checksState: pr.checksState,
            reviewDecision: pr.reviewDecision, latestReviewStates: pr.latestReviewStates,
            headRefOid: pr.headRefOid, approvedCommitOids: pr.approvedCommitOids,
            reviewsFetched: pr.reviewsFetched,
            changesRequestedReviewerLogins: pr.changesRequestedReviewerLogins,
            pendingReviewerLogins: pr.pendingReviewerLogins,
            hasPendingReviewRequest: pr.hasPendingReviewRequest, selfReviewState: pr.selfReviewState,
            labels: pr.labels.map(\.name))
    }

    /// A fresh single-PR read (Merge PR, `crow merge-gate`).
    public init(_ pr: PRMergeSnapshot) {
        self.init(
            number: pr.number, state: pr.state, isDraft: pr.isDraft, mergeable: pr.mergeable,
            mergeStateStatus: pr.mergeStateStatus, checksState: pr.checksState,
            reviewDecision: pr.reviewDecision, latestReviewStates: pr.latestReviewStates,
            headRefOid: pr.headRefOid, approvedCommitOids: pr.approvedCommitOids,
            reviewsFetched: pr.reviewsFetched,
            changesRequestedReviewerLogins: pr.changesRequestedReviewerLogins,
            pendingReviewerLogins: pr.pendingReviewerLogins,
            hasPendingReviewRequest: pr.hasPendingReviewRequest, selfReviewState: pr.selfReviewState,
            labels: pr.labels)
    }

    /// Whether the PR carries `crow:merge` (any case).
    public var hasMergeLabel: Bool {
        labels.contains { $0.caseInsensitiveCompare(AutoMergeController.autoMergeLabel) == .orderedSame }
    }
}

/// What counts as an approval before any merge-without-review relaxation.
public enum MergeGateApproval: String, Sendable, Equatable {
    /// `reviewDecision == "APPROVED"`: the CI queue's rule for a PR no session
    /// of this Crow ships.
    case decision
    /// The board's rule (`PRStatus.ReviewStatus.from`): an approving latest
    /// review also counts when the repo requires none. The Merge PR action's
    /// rule, so the card that offered Merge PR and the gate agree.
    case board
    /// The board's rule for a merge nobody presses (crow#1817, a Ship PR): the approving latest review must have been given on the PR's
    /// head, and no review request may be pending. A repo that requires no
    /// review keeps an approval through later pushes, and GitHub hides a
    /// change request from `latestReviews` once its author is re-requested,
    /// so the board's rule alone would merge commits nobody approved, or
    /// merge while the reviewer who objected is still looking.
    case unattended

    /// The rule for a PR whose session's setting is `mode` (crow#1817). A Ship
    /// PR's merge is unattended, so every automated reader of the gate for it
    /// (the watcher, `crow merge-gate`, both CI queues) uses ``unattended``
    /// and they give one answer. `.board` stays as it is: it is Merge PR's
    /// rule, and a person pressing the button is the human step `unattended`
    /// stands in for. Any other PR keeps `fallback`, the caller's own rule.
    public static func forMode(_ mode: SessionAutonomy?, otherwise fallback: MergeGateApproval) -> MergeGateApproval {
        guard mode == .ship, fallback != .board else { return fallback }
        return .unattended
    }
}

/// The repo's rules a caller applies.
public struct MergeGateRules: Sendable, Equatable {
    public var approval: MergeGateApproval
    /// The repo is on a ``WorkspaceInfo/mergeWithoutReviewRepos`` list
    /// (CROW-1763): an empty review decision passes too, on the conditions in
    /// ``MergeGate/reviewReasons(_:rules:)``.
    public var mergeWithoutReview: Bool
    /// The repo self-reviews (``WorkspaceInfo/selfReviewRepos``, CROW-1767):
    /// on the merge-without-review path the head's `crow/review` must pass.
    public var selfReview: Bool
    /// The PR's session is set to Ship and crowd never put `crow:merge` on it
    /// (``StoredMergeSetting/shipsUnlabeled(onPR:)``). While the PR has
    /// `ci:full` it then needs no label.
    public var shipsUnlabeled: Bool

    public init(
        approval: MergeGateApproval = .decision, mergeWithoutReview: Bool = false, selfReview: Bool = false,
        shipsUnlabeled: Bool = false
    ) {
        self.approval = approval
        self.mergeWithoutReview = mergeWithoutReview
        self.selfReview = selfReview
        self.shipsUnlabeled = shipsUnlabeled
    }

    /// These rules, with an approval required whatever the repo's lists say.
    var requiringApproval: MergeGateRules {
        var rules = self
        rules.mergeWithoutReview = false
        return rules
    }

    /// `reviewDecision == "APPROVED"`, nothing relaxed: the rule every caller
    /// had before the repo lists existed.
    public static let approvedOnly = MergeGateRules()

    /// The repo's lists, read from `config` for the PR's base repo.
    public static func forRepo(
        _ repoSlug: String, config: AppConfig?, approval: MergeGateApproval = .decision
    ) -> MergeGateRules {
        MergeGateRules(
            approval: approval,
            mergeWithoutReview: config?.mergesWithoutReview(repoSlug: repoSlug) ?? false,
            selfReview: config?.selfReviews(repoSlug: repoSlug) ?? false)
    }
}

/// Why a PR may not merge now. Raw values are grep-stable codes: they land in
/// the automation log and in `crow merge-gate`'s `codes`.
public enum MergeGateReason: String, Sendable, Equatable, CaseIterable {
    case notOpen = "not-open"
    case draft = "draft"
    case noMergeLabel = "no-crow-merge-label"
    case conflicting = "conflicting"
    case mergeabilityUnknown = "mergeability-unknown"
    case checksNotPassing = "checks-not-passing"
    case behind = "behind"
    case notClean = "not-clean"
    case changesRequested = "changes-requested"
    case notApproved = "not-approved"
    /// Merge-without-review only: no check or status ever reported.
    case noChecksRan = "no-checks-ran"
    /// Merge-without-review in a self-review repo: `crow/review` hasn't passed.
    case selfReviewMissing = "self-review-missing"
    case selfReviewPending = "self-review-pending"
    case selfReviewFailing = "self-review-failing"
    /// Merge-without-review and the unattended approval: the per-reviewer
    /// reads weren't fetched.
    case reviewsNotFetched = "reviews-not-fetched"
    /// Merge-without-review only: a latest review requests changes.
    case changeRequestStands = "change-request-stands"
    /// Merge-without-review and the unattended approval: a review request is
    /// pending, which may hide a change request.
    case reviewRequestPending = "review-request-pending"
    /// The unattended approval only: no approving review was given on the
    /// PR's head, only on earlier commits.
    case approvalStale = "approval-stale"
    /// The PR's setting is Hold or Ask me (crow#1977): only a person merges it.
    case onHold = "hold"
    case askMe = "ask-me"

    /// Whether this is a review-half reason (``MergeGate/reviewReasons(_:rules:)``).
    public var isReview: Bool {
        switch self {
        case .changesRequested, .notApproved, .noChecksRan, .selfReviewMissing, .selfReviewPending,
             .selfReviewFailing, .reviewsNotFetched, .changeRequestStands, .reviewRequestPending, .approvalStale:
            return true
        default:
            return false
        }
    }

    /// One plain sentence fragment, for `crow merge-gate` and the watcher's
    /// verdict.
    public func sentence(_ f: MergeGateFacts) -> String {
        switch self {
        case .notOpen: return "it is \(f.state.isEmpty ? "not open" : f.state.lowercased())"
        case .draft: return "it is a draft"
        case .noMergeLabel: return "it has no crow:merge label"
        case .conflicting: return "it has merge conflicts"
        case .mergeabilityUnknown: return "GitHub hasn't worked out whether it can merge yet"
        case .checksNotPassing:
            return f.checksState.isEmpty
                ? "no check has reported on it, and Crow merges only a PR whose checks passed. If its repo has no "
                    + "CI, merge it on GitHub"
                : "its checks aren't all passing (\(f.checksState.lowercased()))"
        case .behind: return "it is behind its base branch (Crow updates the branch before it merges)"
        case .notClean:
            return "GitHub doesn't report it ready to merge (merge state \(f.mergeStateStatus))"
        case .changesRequested: return "changes were requested"
        case .notApproved:
            return "it isn't approved (review decision \(f.reviewDecision.isEmpty ? "none" : f.reviewDecision))"
        case .noChecksRan:
            return "no check has reported on it, and a repo that merges without review needs at least one"
        case .selfReviewMissing: return "no self-review (crow/review) has reported on its head"
        case .selfReviewPending: return "the self-review (crow/review) of its head is still running"
        case .selfReviewFailing: return "the self-review (crow/review) requested changes"
        case .reviewsNotFetched: return "its reviews weren't read, so Crow can't tell that nobody objected"
        case .changeRequestStands: return "a reviewer's change request still stands"
        case .reviewRequestPending: return "a review request is still pending"
        case .approvalStale:
            let head = f.headRefOid.isEmpty ? "" : " (\(f.headRefOid.prefix(7)))"
            return "it was approved on an earlier commit, not its head\(head): an unattended merge needs an "
                + "approval of the head"
        case .onHold: return "it is on Hold: only a person merges it"
        case .askMe: return "it is set to Ask me: Crow merges it only once you choose Ship"
        }
    }
}

/// The gate's answer.
public struct MergeGateVerdict: Sendable, Equatable {
    public var reasons: [MergeGateReason]
    public var pass: Bool { reasons.isEmpty }

    public init(reasons: [MergeGateReason]) {
        self.reasons = reasons
    }
}

public enum MergeGate {
    /// The whole gate: may Crow merge the PR now?
    ///
    /// The PR state half (``stateReasons(_:requireMergeLabel:)``) plus the
    /// review half (``reviewReasons(_:rules:)``). This is exactly the
    /// watcher's bar, minus its per-session bookkeeping: open, not a draft, `crow:merge`
    /// (when `requireMergeLabel`, and not ``MergeGateRules/shipsUnlabeled``),
    /// `MERGEABLE`, checks `SUCCESS`, `CLEAN`,
    /// and the review rule. `setting` is its session's merge setting: Hold and
    /// Ask me add their reason first. Nil when no session of this Crow owns it.
    public static func evaluate(
        _ facts: MergeGateFacts, rules: MergeGateRules, requireMergeLabel: Bool = true, setting: SessionAutonomy? = nil
    ) -> MergeGateVerdict {
        var reasons: [MergeGateReason] = switch setting {
        case .hold: [.onHold]
        case .ask: [.askMe]
        case .ship, nil: []
        }
        // Off is what the label should be then: its setting already says why.
        let unlabeled = rules.shipsUnlabeled && CIGateConvention.hasFullSuiteLabel(names: facts.labels)
        let state = stateReasons(facts, requireMergeLabel: requireMergeLabel && reasons.isEmpty && !unlabeled)
        reasons += state
        // A closed or merged PR has nothing left to explain.
        guard !state.contains(.notOpen) else { return MergeGateVerdict(reasons: reasons) }
        var review = reviewReasons(facts, rules: rules)
        // "No check has reported" already says it once.
        if state.contains(.checksNotPassing) { review.removeAll { $0 == .noChecksRan } }
        reasons += review
        return MergeGateVerdict(reasons: reasons)
    }

    /// Every gate except the review: open, not a draft, labeled (when
    /// required), `MERGEABLE`, checks `SUCCESS`, `CLEAN`. `BEHIND` reads as
    /// ``MergeGateReason/behind``, a `DRAFT` or `DIRTY` merge state as the
    /// draft or conflict it already is.
    public static func stateReasons(_ f: MergeGateFacts, requireMergeLabel: Bool = true) -> [MergeGateReason] {
        guard f.state == "OPEN" else { return [.notOpen] }
        var reasons: [MergeGateReason] = []
        if f.isDraft { reasons.append(.draft) }
        if requireMergeLabel && !f.hasMergeLabel { reasons.append(.noMergeLabel) }
        if f.mergeable == "CONFLICTING" {
            reasons.append(.conflicting)
        } else if f.mergeable != "MERGEABLE" {
            reasons.append(.mergeabilityUnknown)
        }
        if f.checksState != "SUCCESS" { reasons.append(.checksNotPassing) }
        switch f.mergeStateStatus {
        case "CLEAN": break
        case "BEHIND": reasons.append(.behind)
        case "DRAFT" where f.isDraft: break
        case "DIRTY" where f.mergeable == "CONFLICTING": break
        default: reasons.append(.notClean)
        }
        return reasons
    }

    /// The review half. Empty when the review passes.
    ///
    /// - Approved under `rules.approval` → passes. That path takes none of
    ///   the gates below.
    /// - `unattended` (crow#1817, a Ship merge) counts the board's
    ///   approval only when the reviews were fetched, an approving review was
    ///   given on the head, and no review request is pending
    ///   (``unattendedApprovalHolds(_:)``). Otherwise those holds are the
    ///   answer, unless the repo merges without review anyway, when the PR is
    ///   judged as if nobody had approved it.
    /// - Otherwise, without `mergeWithoutReview` → `changesRequested` or
    ///   `notApproved`.
    /// - With it (CROW-1763): only an empty review decision can pass
    ///   (`CHANGES_REQUESTED` and `REVIEW_REQUIRED` refuse), and only when at
    ///   least one check reported, the head's `crow/review` passed (in a
    ///   self-review repo, CROW-1767), the reviews were fetched, no latest
    ///   review requests changes, and no review request is pending that could
    ///   hide one (`PRStatus.changesRequestedReviewerIsPending`).
    public static func reviewReasons(_ f: MergeGateFacts, rules: MergeGateRules) -> [MergeGateReason] {
        let board = PRStatus.ReviewStatus.from(
            reviewDecision: f.reviewDecision, latestReviewStates: f.latestReviewStates)
        // What keeps the unattended rule from counting the board's approval.
        var unattendedHolds: [MergeGateReason] = []
        let approved: Bool
        switch rules.approval {
        case .decision: approved = f.reviewDecision == "APPROVED"
        case .board: approved = board == .approved
        case .unattended:
            if board == .approved { unattendedHolds = unattendedApprovalHolds(f) }
            approved = board == .approved && unattendedHolds.isEmpty
        }
        if approved { return [] }
        // An approval of an earlier commit mustn't leave a PR worse off than
        // none: in a repo that merges without review, judge it unreviewed.
        if !unattendedHolds.isEmpty, !(rules.mergeWithoutReview && f.reviewDecision.isEmpty) {
            return unattendedHolds
        }
        let refusal: MergeGateReason =
            f.reviewDecision == "CHANGES_REQUESTED" || (rules.approval != .decision && board == .changesRequested)
            ? .changesRequested : .notApproved
        guard rules.mergeWithoutReview, f.reviewDecision.isEmpty else { return [refusal] }
        var reasons: [MergeGateReason] = []
        if f.checksState.isEmpty { reasons.append(.noChecksRan) }
        if rules.selfReview {
            switch f.selfReviewState {
            case .passing: break
            case .missing, .errored: reasons.append(.selfReviewMissing)
            case .pending: reasons.append(.selfReviewPending)
            case .failing: reasons.append(.selfReviewFailing)
            }
        }
        if !f.reviewsFetched {
            reasons.append(.reviewsNotFetched)
        } else if f.latestReviewStates.contains("CHANGES_REQUESTED") {
            reasons.append(.changeRequestStands)
        } else if PRStatus.changesRequestedReviewerIsPending(
            changesRequestedReviewers: f.changesRequestedReviewerLogins,
            pendingReviewers: f.pendingReviewerLogins,
            anyPendingRequest: f.hasPendingReviewRequest) {
            reasons.append(.reviewRequestPending)
        }
        return reasons
    }

    /// Why the unattended rule doesn't count an approval the board counts
    /// (crow#1817). Empty when it does.
    ///
    /// - The reviews weren't fetched: nothing says which commit was approved,
    ///   or that nobody was re-requested.
    /// - No approving review was given on the head (`approvalStale`). A repo
    ///   that requires no review, or doesn't dismiss stale approvals, keeps
    ///   an approval through later pushes, and those commits are unreviewed.
    /// - A review request is pending (`PRStatus.changesRequestedReviewerIsPending`):
    ///   GitHub hides a change request from `latestReviews` once its author is
    ///   re-requested, so a pending request may be an objection still being
    ///   looked at.
    ///
    /// `MergeNumbers.PR.needsReview(at:mergesWithoutReview:)` reads the same
    /// rule back from a timeline: change both.
    public static func unattendedApprovalHolds(_ f: MergeGateFacts) -> [MergeGateReason] {
        guard f.reviewsFetched else { return [.reviewsNotFetched] }
        var reasons: [MergeGateReason] = []
        let head = f.headRefOid.lowercased()
        if head.isEmpty || !f.approvedCommitOids.contains(where: { $0.lowercased() == head }) {
            reasons.append(.approvalStale)
        }
        if PRStatus.changesRequestedReviewerIsPending(
            changesRequestedReviewers: f.changesRequestedReviewerLogins,
            pendingReviewers: f.pendingReviewerLogins,
            anyPendingRequest: f.hasPendingReviewRequest) {
            reasons.append(.reviewRequestPending)
        }
        return reasons
    }

    /// Whether the review half passes.
    public static func reviewPasses(_ f: MergeGateFacts, rules: MergeGateRules) -> Bool {
        reviewReasons(f, rules: rules).isEmpty
    }
}
