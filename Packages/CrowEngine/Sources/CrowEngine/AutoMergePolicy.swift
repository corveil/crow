import Foundation
import CrowCore
import CrowGit
import CrowPersistence
import CrowProvider

// MARK: - Auto-merge eligibility policy (CROW-1286)
//
// Pure eligibility policy for the auto-merge watcher, split out of
// `AutoMergeController` so a policy change (the skip-reason vocabulary, the
// `BEHIND` update-branch predicate, the authorship and retry helpers) reviews
// apart from the poll loop and the irreversible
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
    /// `applyAutoMerge` and the attempts. Folding them into one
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
        /// The PR asks for auto-merge but the watcher itself is switched off, so
        /// nothing will ever look at it. New with #888: `applyAutoMerge`'s first
        /// guard returns before any per-PR bookkeeping, so this state was
        /// previously invisible except as one hourly global log line.
        case watcherOff = "watcher-off"
        /// Crow's merge of the PR failed. New with #888.
        case directMergeFailed = "direct-merge-failed"
        /// The PR is set to Ship and doesn't pass the merge gate yet
        /// (crow#1817), so Crow doesn't merge it. Re-checked every poll.
        case mergeGateHold = "merge-gate-hold"
        /// Crow couldn't bring the PR into line with its setting several times
        /// in a row (crow#1977): `crow:merge` is missing or left over, or
        /// GitHub auto-merge is still armed. It goes on trying.
        case settingNotApplied = "setting-not-applied"

        /// Whether retrying could change the outcome. Drives whether the UI
        /// warns loudly and whether a notification fires at all.
        var isPermanent: Bool {
            switch self {
            case .noCrowSessionTrailer, .backendLacksAutoMerge, .directMergeFailed:
                true
            case .alreadyEnabled, .notOpen, .draft, .noMergeLabel, .conflicting,
                 .changesRequested, .inFlight, .notInViewerPRs,
                 .updateBranchAlreadyAttempted, .watcherOff, .mergeGateHold, .settingNotApplied:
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
        /// `gateReasons` (crow#1817) is the merge gate's sentence for
        /// `.mergeGateHold`: what still holds the merge. `optInCommand` rides
        /// it when only the missing review holds a green PR, and names the
        /// command that opts the repo in to merging without one (CROW-1763).
        func state(repo: String, optInCommand: String? = nil, gateReasons: String? = nil) -> AutoMergeState? {
            switch self {
            case .mergeGateHold:
                var message = "Ship: Crow merges this PR once the merge gate passes. Waiting on: "
                    + (gateReasons ?? "the merge gate") + "."
                if let optInCommand {
                    message += " To merge this repo's PRs without a review, run: \(optInCommand)"
                }
                return AutoMergeState(phase: .stalled, reason: rawValue, message: message, permanent: false)
            // `publishSettingNotApplied` writes that one: it names what failed.
            case .notOpen, .draft, .noMergeLabel, .conflicting, .changesRequested, .settingNotApplied:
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
                    message: "This PR is set to Ship, but the auto-merge watcher is off, "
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
                    message: "This session's provider backend can't merge PRs for Crow.",
                    permanent: true)
            case .directMergeFailed:
                return AutoMergeState(
                    phase: .blocked, reason: rawValue,
                    message: "Crow tried to merge this PR \(maxMergeFailures) times and it failed each time. Check the PR on GitHub — Crow will not retry.",
                    permanent: true)
            }
        }
    }

    nonisolated static func autoMergeSkipReason(pr: ViewerPR, session: Session) -> AutoMergeSkipReason? {
        guard session.autoMergeEnabledAt == nil else { return .alreadyEnabled }
        guard pr.state == "OPEN" else { return .notOpen }
        guard !pr.isDraft else { return .draft }
        guard hasAutoMergeLabel(pr: pr) || shipsUnlabeled(pr: pr, session: session) else { return .noMergeLabel }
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

    /// Whether `pr` is a Ship PR that has no `crow:merge` because it has
    /// `ci:full` (``StoredMergeSetting/shipsUnlabeled(onPR:)``).
    nonisolated static func shipsUnlabeled(pr: ViewerPR, session: Session) -> Bool {
        CIGateConvention.hasFullSuiteLabel(pr.labels) && session.mergeSetting?.shipsUnlabeled(onPR: pr.url) == true
    }

    /// How many merges of one head may fail, for a reason Crow doesn't know,
    /// before the watcher gives up on it.
    nonisolated static let maxMergeFailures = 3

    /// Why GitHub refused a merge that can go through later, or nil for any
    /// other failure. Nothing merged. The head moved after the gate checked it;
    /// another merge moved the base meanwhile ("Base branch was modified.
    /// Review and try the merge again."), which Crow's own merges in one poll
    /// can cause; or the PR isn't mergeable right now (crow#1817), in gh's
    /// words ("Pull request owner/repo#N is not mergeable: …") or GitHub's
    /// ("Pull Request is not mergeable").
    nonisolated static func mergeRefusal(_ error: Error) -> String? {
        if ManualMergePolicy.isHeadMismatch(error) { return "the head moved after the merge gate checked it" }
        let message: String
        if case ShellRunnerError.nonZeroExit(_, let output) = error {
            message = output
        } else {
            message = error.localizedDescription
        }
        if message.localizedCaseInsensitiveContains("Base branch was modified") {
            return "the base branch moved during the merge"
        }
        return message.localizedCaseInsensitiveContains("is not mergeable")
            ? "GitHub no longer reports it mergeable" : nil
    }

    /// Whether the missing review is all that holds a PR the gate reports only
    /// `not-approved` for, in a repo that hasn't opted in to merging without
    /// one: opting in would merge it (CROW-1763). Drives the opt-in hint.
    nonisolated static func isGreenButUnreviewed(pr: ViewerPR, rules: MergeGateRules) -> Bool {
        guard !rules.mergeWithoutReview, pr.reviewDecision.isEmpty else { return false }
        var optedIn = rules
        optedIn.mergeWithoutReview = true
        return MergeGate.evaluate(MergeGateFacts(pr), rules: optedIn).pass
    }

    /// The command that opts `repo` in to merging without a review, for the
    /// hold's message. Names the workspace that claims the repo when there is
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
        enum Dispatch: String { case none, updateBranch, directMerge }
        var dispatch: Dispatch = .none
        /// Pre-formatted `<key>:<reason>` token for the per-poll summary line.
        /// `nil` when the session was never a candidate (no `.pr` link) — that
        /// is not a skip, it's a session the watcher doesn't speak about.
        var skip: String?
    }
}
