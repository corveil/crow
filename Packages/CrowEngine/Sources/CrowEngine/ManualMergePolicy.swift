import Foundation
import CrowCore
import CrowProvider

/// Why the operator's **Merge PR** click didn't merge (CROW-1598). Raw values
/// are the `gate` strings the `quick-action` RPC returns.
public enum ManualMergeGate: String, Sendable, Equatable {
    case notOpen = "not-open"
    case draft = "draft"
    case headUnknown = "head-unknown"
    case headChanged = "head-changed"
    case conflicting = "conflicting"
    case mergeabilityUnknown = "mergeability-unknown"
    case notApproved = "not-approved"
    case checksNotPassing = "checks-not-passing"
    case notClean = "not-clean"
    case noMergeMethod = "no-merge-method"
    case cannotUpdateBranch = "cannot-update-branch"
    case unsupported = "unsupported"
    case inProgress = "in-progress"
    /// Where the merge train acts, Merge PR sets the PR to Ship, and a session
    /// may not loosen its own setting (crow#1983).
    case mergeSetting = "merge-setting"

    /// Whether handing the merge to the agent could help. Not for a PR that
    /// is already closed or merged, a merge already running, or a head that
    /// moved: the operator has to look at the new commits first, and an agent
    /// merging them would skip that look.
    public var offersAgentFallback: Bool {
        switch self {
        case .notOpen, .headChanged, .inProgress, .mergeSetting: return false
        default: return true
        }
    }
}

/// What a manual merge did (CROW-1598).
public enum ManualMergeResult: Sendable, Equatable {
    /// Merged with `method`, branch deleted. `agentNotified` is whether the
    /// running agent was told so it doesn't push to the deleted branch.
    case merged(prNumber: Int, method: PRMergeMethod, agentNotified: Bool)
    /// A gate failed; nothing was changed on the host.
    case refused(gate: ManualMergeGate, reason: String)
    /// The PR was `BEHIND` its base, so Crow asked GitHub to update the
    /// branch instead. The operator merges again once checks pass.
    case branchUpdating(prNumber: Int)
    /// The merge train acts in the PR's repo, so the click set the PR to Ship
    /// and put it at the front of the train, which merges it (crow#1983).
    /// `next` is what it waits for, in words.
    case onTrain(prNumber: Int, next: String)
    /// The same, for a PR the train couldn't merge. An agent mustn't merge it
    /// either, so it gets no fallback.
    case refusedByTrain(gate: ManualMergeGate, reason: String)
    /// The host call itself failed (snapshot read, merge or branch update).
    case failed(reason: String)
    /// The session has no `.pr` link.
    case noPRLink

    /// Whether the PR was merged.
    public var isMerged: Bool {
        if case .merged = self { return true }
        return false
    }

    /// Whether the PR changed on the host (merged, or its branch updated).
    public var changedHost: Bool {
        switch self {
        case .merged, .branchUpdating: return true
        case .refused, .failed, .noPRLink, .onTrain, .refusedByTrain: return false
        }
    }

    /// Whether to offer **Ask agent to merge**, which sends today's prompt.
    public var offersAgentFallback: Bool {
        switch self {
        case .refused(let gate, _): return gate.offersAgentFallback
        case .failed: return true
        case .merged, .branchUpdating, .noPRLink, .onTrain, .refusedByTrain: return false
        }
    }
}

/// The gates a manual merge passes before Crow merges a PR itself
/// (CROW-1598). A manual twin of the watcher's merge gate
/// without its `crow:merge` label and `Crow-Session` trailer gates, which
/// exist to keep the watcher off PRs nobody asked it to merge. A person
/// clicking **Merge PR** is that ask. Every green-state gate stays, and the
/// merge never passes `--admin`, so branch protection (corveil's `ci:full`
/// CI Gate included) still has the last word.
public enum ManualMergePolicy {
    public enum Decision: Sendable, Equatable {
        case merge(PRMergeMethod)
        case updateBranch
        case refuse(ManualMergeGate, String)
    }

    /// Decide what to do with `pr`, freshly fetched. `expectedHeadSha` is the
    /// head the operator was shown, full or abbreviated (at least 7 hex
    /// characters, matched as a prefix); nil or empty skips that check (the
    /// CLI without `--head-sha`). Either way the merge pins the full head it
    /// read.
    ///
    /// `rules` is the review half's rule (crow#1817, ``MergeGate``). The
    /// default is the board's approval rule and nothing relaxed. The caller
    /// passes the repo's merge-without-review and self-review lists, so Merge
    /// PR follows the watcher's rule.
    public nonisolated static func decide(
        _ pr: PRMergeSnapshot, expectedHeadSha: String?, canUpdateBranch: Bool,
        rules: MergeGateRules = MergeGateRules(approval: .board)
    ) -> Decision {
        let ref = "PR #\(pr.number)"
        guard pr.state == "OPEN" else {
            return .refuse(.notOpen, "\(ref) is \(pr.state.isEmpty ? "not open" : pr.state.lowercased()), so there is nothing to merge")
        }
        guard !pr.isDraft else {
            return .refuse(.draft, "\(ref) is a draft")
        }
        guard !pr.headRefOid.isEmpty else {
            return .refuse(.headUnknown, "GitHub didn't report \(ref)'s head commit, so the merge can't be pinned to it")
        }
        if let expected = expectedHeadSha?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty,
           !pr.headMatches(expected) {
            // Show the fetched head at the length the operator gave, so two
            // SHAs that differ past the seventh character don't read alike.
            let shown = String(pr.headRefOid.prefix(max(7, expected.count)))
            return .refuse(.headChanged,
                "\(ref) changed since you looked: its head is now \(shown), not \(expected). "
                + "Look at the new commits, then merge again")
        }
        guard pr.mergeable != "CONFLICTING" else {
            return .refuse(.conflicting, "\(ref) has merge conflicts")
        }
        guard pr.mergeable == "MERGEABLE" else {
            return .refuse(.mergeabilityUnknown, "GitHub is still working out whether \(ref) can merge; try again in a moment")
        }
        // The board's rule (`PRStatus.ReviewStatus.from`): an approving latest
        // review counts when the repo requires none, so the card that showed
        // Merge PR and this gate agree. The shared merge gate's review half
        // (crow#1817) applies it, plus the repo's merge-without-review rule
        // when `rules` carries one.
        let facts = MergeGateFacts(pr)
        let reviewReasons = MergeGate.reviewReasons(facts, rules: rules)
        guard reviewReasons.isEmpty else {
            let review = PRStatus.ReviewStatus.from(
                reviewDecision: pr.reviewDecision, latestReviewStates: pr.latestReviewStates)
            let decision: String
            if rules.mergeWithoutReview, pr.reviewDecision.isEmpty, review != .changesRequested {
                // On the merge-without-review path: say what holds it.
                decision = reviewReasons.map { $0.sentence(facts) }.joined(separator: "; ")
            } else {
                switch review {
                case .changesRequested: decision = "changes requested"
                default: decision = pr.reviewDecision.isEmpty ? "no approving review" : "review decision \(pr.reviewDecision)"
                }
            }
            return .refuse(.notApproved, "\(ref) isn't approved (\(decision))")
        }
        if pr.mergeStateStatus == "BEHIND" {
            guard canUpdateBranch else {
                return .refuse(.cannotUpdateBranch, "\(ref) is behind its base branch and Crow can't update it here")
            }
            return .updateBranch
        }
        guard pr.checksState == "SUCCESS" else {
            let checks = pr.checksState.isEmpty ? "no check results" : pr.checksState.lowercased()
            return .refuse(.checksNotPassing, "\(ref)'s checks aren't all passing (\(checks))")
        }
        guard pr.mergeStateStatus == "CLEAN" else {
            return .refuse(.notClean,
                "GitHub doesn't report \(ref) as ready to merge (merge state \(pr.mergeStateStatus)); "
                + "a required check or review may still be outstanding")
        }
        guard let method = PRMergeMethod.preferred(from: pr.allowedMergeMethods) else {
            return .refuse(.noMergeMethod, "the repository allows no squash, merge or rebase merge")
        }
        return .merge(method)
    }

    /// Whether `gh pr merge --match-head-commit` refused because the head
    /// moved between Crow's read and the merge. GitHub's wording is "Head
    /// branch was modified. Review and try the merge again."
    public nonisolated static func isHeadMismatch(_ error: Error) -> Bool {
        let message: String
        if case ShellRunnerError.nonZeroExit(_, let output) = error {
            message = output
        } else {
            message = error.localizedDescription
        }
        return message.localizedCaseInsensitiveContains("Head branch was modified")
    }

    /// The one line typed into a running agent once its PR is merged, so it
    /// doesn't push to the deleted branch.
    public nonisolated static func agentNotice(prNumber: Int, prURL: String, branch: String) -> String {
        let branchText = branch.isEmpty ? "its branch" : "its branch `\(branch)`"
        return "Crow merged PR #\(prNumber) (\(prURL)) and deleted \(branchText). "
            + "Don't push to that branch again; start any follow-up from the latest base branch.\n"
    }
}
