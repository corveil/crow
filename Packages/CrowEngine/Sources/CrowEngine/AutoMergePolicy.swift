import Foundation
import CrowCore
import CrowGit
import CrowPersistence
import CrowProvider

// MARK: - Auto-merge eligibility policy (CROW-1286)
//
// Pure eligibility policy for the auto-merge watcher, split out of
// `AutoMergeController` so a policy change (the skip-reason vocabulary, the
// direct-merge gates, the `BEHIND` update-branch predicate, the authorship and
// retry helpers) reviews apart from the poll loop and the three irreversible
// attempt paths. Everything here is `nonisolated static` — no state, no side
// effects. Declared on `AutoMergeController` so the nested-type spellings
// (`AutoMergeController.AutoMergeSkipReason` / `.AutoMergeOutcome`) and the
// `@testable` / `IssueTracker.*` facade call sites stay put.
extension AutoMergeController {
    /// Whether the watcher evaluates `session` at all: not the Manager, and
    /// not a review session (CROW-1767). Before self-review a review session's
    /// PR was someone else's, so the authorship check (`noCrowSessionTrailer`)
    /// stopped it. A self-review session shares its PR with the local work
    /// session that wrote it, so that check passes, and the review session
    /// would publish verdicts and race the work session to merge. Same rule as
    /// `AutoRebaseController.sessionEligibleForAutoRebase`.
    nonisolated static func sessionEligibleForAutoMerge(_ session: Session) -> Bool {
        !session.isManager && session.kind != .review
    }

    nonisolated static func shouldAttemptAutoMerge(pr: ViewerPR, session: Session) -> Bool {
        autoMergeSkipReason(pr: pr, session: session) == nil
    }

    /// Why `pr` is not an auto-merge candidate, or `nil` when it is one.
    ///
    /// The reason exists so a skip leaves a trace: `shouldAttemptAutoMerge`
    /// used to collapse six distinct guards into a bare `false`, which is why
    /// "why wasn't this PR merged?" was unanswerable after the fact (CROW-782).
    /// `applyAutoMerge` logs the reason per PR each poll; the boolean helper
    /// above is derived from this one so the two can never disagree.
    ///
    /// Raw values are the strings that land in the automation log — keep them
    /// stable enough to grep for. The first six are the pure eligibility
    /// guards `autoMergeSkipReason` evaluates; the rest are runtime outcomes
    /// that used to live as bare string literals scattered across
    /// `applyAutoMerge` and `attemptEnableAutoMerge`. Folding them into one
    /// type is what lets a reason carry a human sentence and a permanence flag
    /// to the UI instead of dying in the log file (#888).
    enum AutoMergeSkipReason: String, Sendable {
        case alreadyEnabled = "already-enabled"
        case notOpen = "not-open"
        case draft = "draft"
        case noMergeLabel = "no-crow-merge-label"
        case conflicting = "conflicting"
        case changesRequested = "changes-requested"
        case inFlight = "in-flight"
        case notInViewerPRs = "not-in-viewer-prs"
        case updateBranchAlreadyAttempted = "update-branch-already-attempted-for-head"
        case noCrowSessionTrailer = "no-crow-session-trailer"
        case backendLacksAutoMerge = "backend-lacks-auto-merge-capability"
        case repoDisallowsAutoMerge = "repo-disallows-auto-merge"
        /// The repo forbids the host's auto-merge queue, so `--auto` can never
        /// succeed — but the PR isn't green enough for the direct-merge
        /// fallback *yet*. Transient by design: labels are usually applied
        /// while CI is still running, and latching here would freeze the PR
        /// before it could ever qualify. New with #888.
        case repoDisallowsAutoMergePending = "repo-disallows-auto-merge-not-yet-mergeable"
        /// The PR asks for auto-merge but the watcher itself is switched off, so
        /// nothing will ever look at it. New with #888: `applyAutoMerge`'s first
        /// guard returns before any per-PR bookkeeping, so this state was
        /// previously invisible except as one hourly global log line.
        case watcherOff = "watcher-off"
        /// The repo forbids the host's auto-merge queue and Crow's direct-merge
        /// fallback also failed. New with #888.
        case directMergeFailed = "direct-merge-failed"
        /// The session is full-stop (crow#1817, `session.autonomy`): Crow
        /// never merges its PR, whatever its label says.
        case fullStop = "full-stop"
        /// The session is full-send (crow#1817), or the workspace holds merges
        /// in its self-review repos (crow#1896), and the PR doesn't pass the
        /// merge gate yet, so Crow doesn't arm or attempt its merge. Re-checked
        /// every poll.
        case mergeGateHold = "merge-gate-hold"

        /// Whether retrying could change the outcome. Drives whether the UI
        /// warns loudly and whether a notification fires at all.
        var isPermanent: Bool {
            switch self {
            case .noCrowSessionTrailer, .backendLacksAutoMerge,
                 .repoDisallowsAutoMerge, .directMergeFailed:
                true
            case .alreadyEnabled, .notOpen, .draft, .noMergeLabel, .conflicting,
                 .changesRequested, .inFlight, .notInViewerPRs,
                 .updateBranchAlreadyAttempted, .watcherOff, .repoDisallowsAutoMergePending,
                 .fullStop, .mergeGateHold:
                false
            }
        }

        /// The verdict to publish for the UI, or `nil` to stay quiet.
        ///
        /// Deliberately silent for everything the PR pill *already* renders —
        /// a conflicting PR draws the conflict chip, a CHANGES_REQUESTED one
        /// draws a red review chip, an unlabeled one simply has no 🏷. Adding
        /// a second chip saying the same thing would be the exact "two surfaces
        /// disagreeing" failure CROW-773 consolidated the vocabulary to avoid.
        /// What's published is only what nothing else on screen can tell you.
        ///
        /// The two extra parameters only change `.repoDisallowsAutoMergePending`
        /// (CROW-1763): `mergesWithoutReview` drops "and it's approved" for a
        /// repo on a merge-without-review list, and `optInCommand` (set when
        /// the PR is green and only the missing review holds it) names the
        /// command that opts the repo in. `selfReviewHold` (CROW-1767, set only
        /// on that path, for a repo that also self-reviews) names the
        /// `crow/review` state holding the merge.
        ///
        /// `gateReasons` (crow#1817) is the merge gate's sentence for
        /// `.mergeGateHold`: what still holds a full-send session's merge.
        /// `optInCommand` also rides `.mergeGateHold` when only the missing
        /// review holds a green full-send PR. `holdsForSelfReview` says the
        /// hold, or the failed direct merge, comes from the workspace's
        /// `holdMergeForSelfReview` (crow#1896), not from a full-send session
        /// or a repo that forbids auto-merge.
        func state(
            repo: String, mergesWithoutReview: Bool = false, optInCommand: String? = nil,
            selfReviewHold: SelfReviewState? = nil, gateReasons: String? = nil,
            holdsForSelfReview: Bool = false
        ) -> AutoMergeState? {
            switch self {
            case .fullStop:
                // A setting the operator chose, like `watcherOff`: said on the
                // session, never pushed as a notification.
                return AutoMergeState(
                    phase: .off, reason: rawValue,
                    message: "This session is full-stop, so Crow won't merge its PR, even with "
                        + "crow:merge. Merge it yourself with Merge PR, or switch the session to "
                        + "full-send from its menu.",
                    permanent: false)
            case .mergeGateHold:
                var message = (holdsForSelfReview
                    ? "This workspace holds merges in its self-review repos: Crow merges this PR once "
                        + "the merge gate passes. Waiting on: "
                    : "Full-send: Crow merges this PR once the merge gate passes. Waiting on: ")
                    + (gateReasons ?? "the merge gate") + "."
                if let optInCommand {
                    message += " To merge this repo's PRs without a review, run: \(optInCommand)"
                }
                return AutoMergeState(phase: .stalled, reason: rawValue, message: message, permanent: false)
            case .notOpen, .draft, .noMergeLabel, .conflicting, .changesRequested:
                return nil
            case .alreadyEnabled:
                return AutoMergeState(
                    phase: .enabled, reason: rawValue,
                    message: "Auto-merge is enabled. GitHub will merge this PR once required "
                        + "reviews and checks pass.",
                    permanent: false)
            case .watcherOff:
                return AutoMergeState(
                    phase: .off, reason: rawValue,
                    message: "This PR is labeled crow:merge, but the auto-merge watcher is off, "
                        + "so nothing will merge it. Turn it on in Settings → Automation.",
                    permanent: false)
            case .inFlight:
                return AutoMergeState(
                    phase: .stalled, reason: rawValue,
                    message: "Crow is working on this PR's auto-merge right now.",
                    permanent: false)
            case .notInViewerPRs:
                return AutoMergeState(
                    phase: .stalled, reason: rawValue,
                    message: "This PR didn't appear in the last provider fetch, so Crow can't "
                        + "evaluate it. Usually a scope or rate-limit problem, not the PR itself.",
                    permanent: false)
            case .updateBranchAlreadyAttempted:
                return AutoMergeState(
                    phase: .stalled, reason: rawValue,
                    message: "Crow already tried to update this branch from its base at the "
                        + "current commit. It will re-evaluate once the branch moves.",
                    permanent: false)
            case .noCrowSessionTrailer:
                return AutoMergeState(
                    phase: .blocked, reason: rawValue,
                    message: "No commit on this PR carries a Crow-Session trailer matching a "
                        + "known session, so Crow won't merge it.",
                    permanent: true)
            case .backendLacksAutoMerge:
                return AutoMergeState(
                    phase: .blocked, reason: rawValue,
                    message: "This session's provider backend can't enable auto-merge.",
                    permanent: true)
            case .repoDisallowsAutoMergePending:
                let subject = "\(repo.isEmpty ? "This repository" : repo) has GitHub's "
                    + "\"Allow auto-merge\" setting turned off, so Crow will merge this PR "
                    + "itself"
                let message: String
                if mergesWithoutReview, let selfReviewHold {
                    message = subject + " once checks pass and Crow's self-review passes. "
                        + AutoMergeController.selfReviewHoldSentence(selfReviewHold)
                } else if mergesWithoutReview {
                    message = subject + " once checks pass. This repo is set to merge without a "
                        + "review; a pending review request or requested changes still hold it."
                } else if let optInCommand {
                    message = subject + ". It is green but unreviewed; to merge this repo's PRs "
                        + "without a review, run: \(optInCommand)"
                } else {
                    message = subject + " once checks pass and it's approved."
                }
                return AutoMergeState(
                    phase: .stalled, reason: rawValue, message: message, permanent: false)
            case .repoDisallowsAutoMerge:
                return AutoMergeState(
                    phase: .blocked, reason: rawValue,
                    message: "\(repo.isEmpty ? "This repository" : repo) has GitHub's "
                        + "\"Allow auto-merge\" setting turned off, and the PR isn't in a state "
                        + "Crow can safely merge directly. Enable it in the repo's "
                        + "Settings → General, or merge by hand.",
                    permanent: true)
            case .directMergeFailed:
                return AutoMergeState(
                    phase: .blocked, reason: rawValue,
                    message: (holdsForSelfReview
                        ? "Crow's direct merge of this PR failed. "
                        : "\(repo.isEmpty ? "This repository" : repo) forbids GitHub "
                            + "auto-merge and Crow's direct merge failed. ")
                        + "Check the PR on GitHub — Crow will not retry.",
                    permanent: true)
            }
        }
    }

    nonisolated static func autoMergeSkipReason(pr: ViewerPR, session: Session) -> AutoMergeSkipReason? {
        guard session.autoMergeEnabledAt == nil else { return .alreadyEnabled }
        guard pr.state == "OPEN" else { return .notOpen }
        guard !pr.isDraft else { return .draft }
        guard pr.labels.contains(where: { $0.name.caseInsensitiveCompare(autoMergeLabel) == .orderedSame }) else { return .noMergeLabel }
        guard pr.mergeable != "CONFLICTING" else { return .conflicting }
        guard pr.reviewDecision != "CHANGES_REQUESTED" else { return .changesRequested }
        return nil
    }

    /// Whether `pr` carries the `crow:merge` label. Split out of
    /// `autoMergeSkipReason` so the watcher-off path can tell "the user asked
    /// for auto-merge and nothing is listening" apart from "this PR was never
    /// labeled", without re-running the whole guard chain (#888).
    nonisolated static func hasAutoMergeLabel(pr: ViewerPR) -> Bool {
        pr.labels.contains { $0.name.caseInsensitiveCompare(autoMergeLabel) == .orderedSame }
    }

    /// True when `gh pr merge --auto` failed for a permanent repo/policy
    /// reason that will not clear on retry — specifically when the repo has
    /// GitHub "Allow auto-merge" disabled. Keyed on the policy phrase only:
    /// `gh` embeds the GraphQL mutation name `enablePullRequestAutoMerge` in
    /// *every* error from that mutation (including transient ones like
    /// "Pull request is in clean status"), so matching the bare field name
    /// would freeze retryable cases for the process lifetime (CROW-621).
    nonisolated static func isPermanentAutoMergeFailure(_ error: Error) -> Bool {
        let message: String
        if case ShellRunnerError.nonZeroExit(_, let output) = error {
            message = output
        } else {
            message = error.localizedDescription
        }
        return message.localizedCaseInsensitiveContains("Auto merge is not allowed for this repository")
    }

    /// Whether a merge was refused because the PR isn't mergeable right now
    /// (crow#1817), so nothing merged: gh's own check ("Pull request
    /// owner/repo#N is not mergeable: …") or GitHub's ("Pull Request is not
    /// mergeable").
    nonisolated static func isNotMergeableNow(_ error: Error) -> Bool {
        let message: String
        if case ShellRunnerError.nonZeroExit(_, let output) = error {
            message = output
        } else {
            message = error.localizedDescription
        }
        return message.localizedCaseInsensitiveContains("is not mergeable")
    }

    /// The green-state gates a PR must clear before Crow will merge it *itself*.
    ///
    /// `shouldAttemptAutoMerge` is a much weaker bar on purpose: that path hands
    /// GitHub a queued request and lets GitHub enforce required checks and
    /// reviews before anything lands. A direct merge has no such backstop — it
    /// merges now — so every gate GitHub would have applied has to be re-checked
    /// here (#888).
    ///
    /// `mergeStateStatus == "CLEAN"` is GitHub's own "the merge button is
    /// green", which already excludes `BLOCKED`, `UNSTABLE`, `BEHIND`,
    /// `HAS_HOOKS` and `DIRTY`. The other three gates are deliberate belt and
    /// braces: this predicate is the only thing standing between a labeled PR
    /// and an irreversible merge, so it re-states rather than infers.
    ///
    /// By default the review gate is `reviewDecision == "APPROVED"`. A repo
    /// with no required reviewers reports `reviewDecision == ""`, so by default
    /// the fallback never merges there: refusing to merge something a human
    /// never approved is the right side to err on.
    ///
    /// `mergeWithoutReview` is the per-repo opt-in for exactly that repo
    /// (CROW-1763, ``WorkspaceInfo/mergeWithoutReviewRepos``). It relaxes the
    /// review gate and nothing else — see ``reviewGatePasses(pr:mergeWithoutReview:selfReview:)``.
    ///
    /// `selfReview` is the repo's self-review opt-in (CROW-1767,
    /// ``WorkspaceInfo/selfReviewRepos``). It adds the `crow/review` gate to the
    /// merge-without-review path, and changes nothing else.
    ///
    /// `approval` is what counts as an approval: `.decision` by default, and
    /// `.unattended` for a full-send session (crow#1817,
    /// ``MergeGateApproval/forMode(_:otherwise:)``), whose merge is held on
    /// that rule: an approving latest review given on the head, with no review
    /// request pending.
    nonisolated static func directMergeGatesPass(
        pr: ViewerPR, session: Session, mergeWithoutReview: Bool = false, selfReview: Bool = false,
        approval: MergeGateApproval = .decision
    ) -> Bool {
        guard greenApartFromReview(pr: pr, session: session) else { return false }
        return reviewGatePasses(
            pr: pr, mergeWithoutReview: mergeWithoutReview, selfReview: selfReview, approval: approval)
    }

    /// Every direct-merge gate except the review one: eligible, `CLEAN`,
    /// `MERGEABLE`, checks `SUCCESS`. Split out so the pending verdict can tell
    /// "green, only the review is missing" apart from "still waiting on CI"
    /// (CROW-1763).
    ///
    /// The green-state gates are ``MergeGate/stateReasons(_:requireMergeLabel:)``
    /// since crow#1817, the half of the one merge gate that isn't the review.
    nonisolated static func greenApartFromReview(pr: ViewerPR, session: Session) -> Bool {
        guard shouldAttemptAutoMerge(pr: pr, session: session) else { return false }
        return MergeGate.stateReasons(MergeGateFacts(pr), requireMergeLabel: true).isEmpty
    }

    /// The review half of ``directMergeGatesPass(pr:session:mergeWithoutReview:selfReview:)``.
    ///
    /// - Default: `reviewDecision == "APPROVED"`, exactly as before CROW-1763.
    /// - `mergeWithoutReview`: `APPROVED`, or `""` (the repo requires no
    ///   review). `CHANGES_REQUESTED` and `REVIEW_REQUIRED` still refuse. Two
    ///   gates are added on this path only, so the `APPROVED` path is unchanged:
    ///   - **At least one check ran.** A repo with no branch protection has
    ///     nothing that says which checks matter, so a PR with zero checks must
    ///     not count as green. GitHub's `statusCheckRollup` is null when no
    ///     check or status ever reported, which Crow records as
    ///     `checksState == ""`; `SUCCESS` therefore means at least one ran. The
    ///     check is restated here rather than inferred from the gate above.
    ///   - **No standing change request.** Without required reviews GitHub
    ///     can leave `reviewDecision` empty after someone requested changes,
    ///     so the per-reviewer data is read too, and only when it was actually
    ///     fetched (`reviewsFetched`): an empty `latestReviewStates` on the
    ///     stale-PR query means "not selected", not "nobody objected". A
    ///     visible `CHANGES_REQUESTED` refuses, and so does
    ///     `PRStatus.changesRequestedReviewerIsPending`, which catches the
    ///     change request GitHub hides from `latestReviews` once its author is
    ///     re-requested. That second rule can't tell a hidden change request
    ///     from a fresh one, so on this path **any pending review request holds
    ///     the merge** until the reviewer responds: a repo that merges without
    ///     review shouldn't be asking for one.
    ///   - **Self-review passed** (`selfReview` only, CROW-1767). In a repo
    ///     that self-reviews, Crow's own review stands in for the missing
    ///     human one, so the head's `crow/review` status must be `SUCCESS`.
    ///     `checksState == "SUCCESS"` already refuses a pending or failing
    ///     status, but not a missing one: a PR whose review hasn't started has
    ///     no `crow/review` at all, and would merge unreviewed the moment CI
    ///     went green. See ``selfReviewHold(pr:)``.
    ///
    /// Since crow#1817 this is ``MergeGate/reviewReasons(_:rules:)`` with the
    /// watcher's rules, the review half the Merge PR action and the CI queue
    /// share. The approval is `reviewDecision == "APPROVED"` by default; a
    /// full-send session passes `.unattended`, so an approving latest review
    /// counts when the decision is empty, but only one given on the head, and
    /// none while a review request is pending.
    nonisolated static func reviewGatePasses(
        pr: ViewerPR, mergeWithoutReview: Bool, selfReview: Bool = false, approval: MergeGateApproval = .decision
    ) -> Bool {
        MergeGate.reviewPasses(
            MergeGateFacts(pr),
            rules: MergeGateRules(approval: approval, mergeWithoutReview: mergeWithoutReview, selfReview: selfReview))
    }

    /// The `crow/review` state holding `pr`'s merge in a self-review repo, or
    /// `nil` when the head's self-review passed (CROW-1767). A missing,
    /// pending or failing status all hold.
    nonisolated static func selfReviewHold(pr: ViewerPR) -> SelfReviewState? {
        pr.selfReviewState == .passing ? nil : pr.selfReviewState
    }

    /// The self-review hold to name on the pending verdict, or `nil`. Set only
    /// on the path the `crow/review` gate applies to: a merge-without-review
    /// repo that also self-reviews, for a PR nobody approved under `approval`.
    nonisolated static func pendingSelfReviewHold(
        pr: ViewerPR, mergeWithoutReview: Bool, selfReview: Bool, approval: MergeGateApproval = .decision
    ) -> SelfReviewState? {
        guard selfReview, mergeWithoutReview,
              !reviewGatePasses(pr: pr, mergeWithoutReview: false, approval: approval) else { return nil }
        return selfReviewHold(pr: pr)
    }

    /// The sentence the pending verdict uses for a `crow/review` hold.
    nonisolated static func selfReviewHoldSentence(_ hold: SelfReviewState) -> String {
        switch hold {
        case .missing:
            return "Held on crow/review: no self-review has reported on this commit yet."
        case .errored:
            return "Held on crow/review: the self-review of this commit stopped before a verdict."
        case .pending:
            return "Held on crow/review: the self-review of this commit is still running."
        case .failing:
            return "Held on crow/review: the self-review requested changes. Push a fix to get a "
                + "fresh review."
        case .passing:
            return "crow/review passed."
        }
    }

    /// The change-request half of the opt-in review gate. See
    /// ``reviewGatePasses(pr:mergeWithoutReview:selfReview:)``.
    nonisolated static func noStandingChangeRequest(pr: ViewerPR) -> Bool {
        guard pr.reviewsFetched else { return false }
        guard !pr.latestReviewStates.contains("CHANGES_REQUESTED") else { return false }
        return !PRStatus.changesRequestedReviewerIsPending(
            changesRequestedReviewers: pr.changesRequestedReviewerLogins,
            pendingReviewers: pr.pendingReviewerLogins,
            anyPendingRequest: pr.hasPendingReviewRequest)
    }

    /// Whether any check or status reported on the PR's head. See
    /// ``reviewGatePasses(pr:mergeWithoutReview:selfReview:)``: an empty `checksState` is
    /// how a PR with no checks at all reaches Crow.
    nonisolated static func atLeastOneCheckRan(pr: ViewerPR) -> Bool {
        !pr.checksState.isEmpty
    }

    /// Whether the PR is green on every direct-merge gate and is held only by
    /// the missing review (`reviewDecision == ""`), in a repo that hasn't opted
    /// in to merging without one. Drives the opt-in hint on the pending
    /// verdict (CROW-1763). A PR approved under `approval` (a full-send
    /// session's approving latest review, crow#1817) isn't unreviewed.
    nonisolated static func isGreenButUnreviewed(
        pr: ViewerPR, session: Session, mergeWithoutReview: Bool, approval: MergeGateApproval = .decision
    ) -> Bool {
        guard !mergeWithoutReview, pr.reviewDecision.isEmpty,
              !reviewGatePasses(pr: pr, mergeWithoutReview: false, approval: approval) else { return false }
        return greenApartFromReview(pr: pr, session: session)
            && reviewGatePasses(pr: pr, mergeWithoutReview: true)
    }

    /// The command that opts `repo` in to merging without a review, for the
    /// pending verdict. Names the workspace that claims the repo when there is
    /// one. `--merge-without-review-repo` replaces the whole list, so the
    /// command keeps the workspace's existing entries.
    nonisolated static func mergeWithoutReviewOptInCommand(repo: String, config: AppConfig?) -> String {
        let owner = config?.workspace(forRepoSlug: repo)
        let workspace = owner?.name ?? "<workspace>"
        let repos = (owner?.mergeWithoutReviewRepos ?? []) + [repo]
        let quotedWorkspace = workspace.contains(" ") ? "\"\(workspace)\"" : workspace
        return "crow workspace edit --workspace \(quotedWorkspace) "
            + repos.map { "--merge-without-review-repo \($0)" }.joined(separator: " ")
    }

    /// Why Crow merges a PR itself instead of arming GitHub auto-merge.
    enum DirectMergeCause: Sendable, Equatable {
        /// The repo has GitHub's "Allow auto-merge" off (#888).
        case repoDisallowsAutoMerge
        /// The session is full-send (crow#1817).
        case fullSend
        /// The workspace holds merges in its self-review repos (crow#1896).
        case selfReviewHold

        /// Whether the merge is pinned to the head the merge gate checked.
        var pinsHead: Bool { self != .repoDisallowsAutoMerge }

        /// Why a pinned merge was Crow's to make, for the log and the chip.
        var pinnedReason: String {
            switch self {
            case .fullSend: "its session is full-send"
            case .selfReviewHold: "its workspace holds merges in self-review repos"
            case .repoDisallowsAutoMerge: "its repo disallows auto-merge"
            }
        }
    }

    /// Whether Crow should merge `pr` directly instead of enabling auto-merge,
    /// because the repo has GitHub's "Allow auto-merge" setting off.
    ///
    /// Gated on an *explicit* `false`: `repoAutoMergeAllowed` is `nil` whenever
    /// the field wasn't fetched (GitLab, a partial SAML recovery, a cached
    /// record from before #888), and treating unknown as "forbidden" would turn
    /// every such PR into a direct merge — precisely the blast radius this
    /// feature must not have.
    nonisolated static func shouldDirectMerge(
        pr: ViewerPR, session: Session, mergeWithoutReview: Bool = false, selfReview: Bool = false,
        approval: MergeGateApproval = .decision
    ) -> Bool {
        guard pr.repoAutoMergeAllowed == false else { return false }
        return directMergeGatesPass(
            pr: pr, session: session, mergeWithoutReview: mergeWithoutReview, selfReview: selfReview,
            approval: approval)
    }

    /// Decide whether a merge candidate should have its branch updated from
    /// base *before* merging. True only when the PR is otherwise mergeable
    /// (`shouldAttemptAutoMerge`) but GitHub reports it `BEHIND` its base —
    /// the "out-of-date with the base branch" state that makes `gh pr merge`
    /// fail with HTTP 422. Real conflicts never qualify: `CONFLICTING` is
    /// already gated by `shouldAttemptAutoMerge`, and `DIRTY` is not `BEHIND`.
    nonisolated static func shouldUpdateBranchBeforeMerge(pr: ViewerPR, session: Session) -> Bool {
        guard shouldAttemptAutoMerge(pr: pr, session: session) else { return false }
        return pr.mergeStateStatus == "BEHIND"
    }

    /// Return true when at least one of the supplied commit messages
    /// carries a `Crow-Session: <uuid>` trailer whose UUID matches a
    /// session in `knownSessionIDs`. Trailer-with-unknown-session is
    /// treated as NOT Crow-authored (acceptance criterion #4).
    nonisolated static func crowAuthored(commitMessages: [String], knownSessionIDs: Set<UUID>) -> Bool {
        for message in commitMessages {
            for uuid in PRAttributionRecorder.extractCrowSessionUUIDs(from: message) {
                if knownSessionIDs.contains(uuid) { return true }
            }
        }
        return false
    }

    /// Max consecutive failed `gh pr update-branch` calls per head state before
    /// the watcher gives up until the head commit changes.
    nonisolated static let maxAutoUpdateBranchFailureRetries = 3

    /// Whether a failed `updateBranch` should be retried on the next poll.
    /// Pure so the policy is unit-testable, matching `shouldRetryFailedRebase`.
    nonisolated static func shouldRetryFailedUpdateBranch(failureCount: Int) -> Bool {
        failureCount < maxAutoUpdateBranchFailureRetries
    }

    /// What one session's auto-merge evaluation did. Returned by
    /// ``evaluateAutoMerge(session:byURL:)`` so the per-poll caller can keep its
    /// aggregate summary line without the loop body reaching into the caller's
    /// counters — the single-session caller has no counters at all.
    struct AutoMergeOutcome {
        enum Dispatch: String { case none, enable, updateBranch, directMerge }
        var dispatch: Dispatch = .none
        /// Pre-formatted `<key>:<reason>` token for the per-poll summary line.
        /// `nil` when the session was never a candidate (no `.pr` link) — that
        /// is not a skip, it's a session the watcher doesn't speak about.
        var skip: String?
    }
}
