import Foundation
import CrowCore
import CrowGit
import CrowPersistence
import CrowProvider

/// The auto-rebase watcher (CROW-318), extracted from `IssueTracker`
/// (CROW-1094). Rebases behind-but-clean PR branches onto their base, defers
/// when the worktree is dirty or diverged, and escalates a wedged branch to a
/// human. Hands a PR whose base has moved on without it for too long to
/// `/crow-catch-up` instead of updating it (crow#1811). Owns all its per-head
/// bookkeeping (in-flight / attempted / deferrals / failure counts / up-to-date
/// heads / stuck-notified). It reads the
/// auto-merge branch-ownership state (owner.autoMergeInFlight / owner.autoUpdateBranchAttempted
/// / shouldUpdateBranchBeforeMerge) and the shared codeBackend /
/// prHasCrowAuthoredCommit / owner.mergeIO through an unowned back-reference to the
/// tracker; `applyPRStatuses` drives it each poll.
@MainActor
final class AutoRebaseController {
    unowned let owner: IssueTracker
    private var appState: AppState { owner.appState }
    private var providerManager: ProviderManager { owner.providerManager }

    /// Local alias mirroring `IssueTracker.ViewerPR` (both are `PRRecord`).
    typealias ViewerPR = PRRecord

    /// Hourly rate-limit for the idle auto-rebase watcher's steady-state
    /// "nothing happened" line (review #787).
    private var lastAutoRebaseIdleLogAt: Date?

    init(owner: IssueTracker) { self.owner = owner }

    /// PR URLs with an auto-rebase attempt currently in flight. Cleared when
    /// the attempt finishes so the next poll can re-evaluate.
    /// Internal (not private) for `@testable` tests, matching
    /// ``autoReRequestInFlight``.
    var autoRebaseInFlight: Set<String> = []

    /// Per-head-commit guard for auto-rebase, keyed `"<url>\n<headRefOid>"`.
    /// One rebase attempt per head state — a successful rebase rewrites the
    /// head (new key), and a delegated conflict resolution that pushes a new
    /// head also re-arms. Transient outcomes (`.dirtyWorktree`,
    /// `.outOfSyncWithRemote`, and bounded `.failed` retries) un-set the key so
    /// a later poll retries; for the two deferrals, `autoRebaseDeferrals` then
    /// paces how much later. In-memory only.
    /// Internal (not private) so `@testable` tests can read the dispatch
    /// decision without a live backend, matching ``autoReRequestAttempted``.
    var autoRebaseAttempted: Set<String> = []

    /// Heads the git pre-check found already on base (#944).
    ///
    /// Exists because widening the candidate filter made the per-head latch
    /// dangerous: a PR probed while merely `BLOCKED`-and-not-yet-behind would
    /// burn its one attempt, and the base moving afterwards is *invisible* in
    /// `headRefOid` — so the watcher would never look again, which is worse
    /// than the bug #944 set out to fix. `applyAutoRebase` re-arms the latch
    /// from this record; see ``shouldRecheckUpToDateHead`` for when.
    /// In-memory only.
    var autoRebaseUpToDateHeads: [String: AutoRebaseUpToDateHead] = [:]

    /// A head the git pre-check cleared: what GitHub said about it at the time,
    /// and when it is due for another look.
    struct AutoRebaseUpToDateHead {
        let mergeStateStatus: String
        let recheckAt: Date
    }

    /// How long a head that the git pre-check found already on base stays
    /// latched before it is probed again.
    ///
    /// A time-based re-check is not belt-and-braces for the status-change one —
    /// it is the load-bearing half. `mergeStateStatus` is single-valued, so
    /// `BLOCKED` (a required review pending) *outranks* `BEHIND` and simply
    /// stays `BLOCKED` when the base drifts underneath. That is the whole
    /// premise of #944, which means a status-change re-arm can only fire when
    /// BLOCKED finally clears — i.e. once the PR is approved, which is exactly
    /// the serialization this ticket exists to remove. Only the clock notices
    /// pure base drift.
    ///
    /// 900s matches `autoRebaseDeferralMaxDelay` and bounds the steady-state
    /// cost to four `git fetch`es an hour per open PR with a worktree — the
    /// same local probe the pre-check already runs, and well under how long CI
    /// takes, so the detection lag never becomes the critical path.
    nonisolated static let autoRebaseUpToDateRecheckInterval: TimeInterval = 900

    /// Whether a latched up-to-date head is due for another git probe: either
    /// GitHub's view of it changed, or the re-check interval has elapsed. Pure
    /// so the policy is unit-testable without an `IssueTracker` or a clock.
    nonisolated static func shouldRecheckUpToDateHead(
        _ seen: AutoRebaseUpToDateHead, currentStatus: String, now: Date
    ) -> Bool {
        seen.mergeStateStatus != currentStatus || now >= seen.recheckAt
    }

    /// A deferred auto-rebase attempt: why it deferred, how many consecutive
    /// times this head state has deferred, and when it may be retried.
    /// Internal (not private) so `@testable` tests can assert the escalation
    /// count and the reason-change reset.
    struct AutoRebaseDeferral {
        let reason: AutoRebaseDeferReason
        let count: Int
        let retryAt: Date
    }

    /// Deferred auto-rebase attempts per head-key. A deferral un-sets the
    /// `autoRebaseAttempted` key so the head can be re-dispatched, so without
    /// this the retry cadence is "every poll, forever" — a clean-but-stale
    /// worktree re-fetched and re-logged a bare `dispatched` line every 60s
    /// with no outcome ever recorded (#889). Cleared on any non-deferral
    /// outcome. In-memory only. Internal for `@testable` tests.
    var autoRebaseDeferrals: [String: AutoRebaseDeferral] = [:]

    /// Why an auto-rebase attempt deferred rather than rebasing. Raw values are
    /// grep-stable — they are written verbatim to the automation log, like
    /// `AutoMergeSkipReason`.
    enum AutoRebaseDeferReason: String {
        case dirtyWorktree = "dirty-worktree"
        case outOfSyncAhead = "out-of-sync-ahead"
        case outOfSyncDiverged = "out-of-sync-diverged"
        /// An old PR's modernize prompt reached no agent and nothing holds it
        /// (crow#1811): no agent terminal, or it isn't ready.
        case modernizePromptNotSent = "modernize-prompt-not-sent"
    }

    /// One publishable auto-rebase outcome (#944). Carries the payload a
    /// message needs — deferral count, attempt count, git's own error — which
    /// is why this is an enum with associated values rather than
    /// `AutoMergeSkipReason`'s plain `String` raw values. Reason tokens are
    /// shared with `AutoRebaseDeferReason` so the chip and the log agree.
    enum AutoRebaseVerdict {
        case deferred(AutoRebaseDeferReason, count: Int)
        /// `retryLater`: the head was held as only behind before this
        /// (crow#1972), so the hold's clock tries it again; otherwise nothing
        /// does until the head changes.
        case gaveUp(attempts: Int, error: String, retryLater: Bool = false)
        /// The agent has had `maxConflictHandoffsPerHead` prompts for this head
        /// and it still conflicts (CROW-1453).
        case conflictsUnresolved(prompts: Int)
        /// The base has been moving on without this head for longer than
        /// `modernizeAfterDays`, so Crow handed it to `/crow-catch-up`
        /// instead of updating it (crow#1811). `since` is when the oldest base
        /// commit the head lacks landed. `asked` is false while the prompt is
        /// held for an agent that can't take it yet.
        case waitingOnModernize(since: Date, asked: Bool)

        /// Token identical to the one in `crowd-automation.log`. Only
        /// `.gaveUp`, `.conflictsUnresolved` and `.waitingOnModernize` need
        /// new ones.
        var reason: String {
            switch self {
            case .deferred(let reason, _): reason.rawValue
            case .gaveUp: "rebase-failed"
            case .conflictsUnresolved: "conflicts-unresolved"
            case .waitingOnModernize: Self.waitingOnModernizeReason
            }
        }

        static let waitingOnModernizeReason = "waiting-on-modernize"

        var state: AutoRebaseState {
            switch self {
            case .deferred(let reason, let count):
                let stuck = IssueTracker.shouldEscalateDeferral(deferralCount: count)
                return AutoRebaseState(
                    phase: stuck ? .blocked : .stalled,
                    reason: reason.rawValue,
                    message: Self.message(for: reason, count: count, stuck: stuck),
                    permanent: stuck)
            case .gaveUp(let attempts, let error, let retryLater):
                // Git's stderr reaches the DOM only via `chip.title` and
                // `textContent`, so there's no injection vector — but an
                // unbounded one blows out both the tooltip and the
                // notification body.
                let detail = error.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
                return AutoRebaseState(
                    phase: .blocked, reason: reason,
                    message: "Crow's rebase failed \(attempts) times in a row and "
                        + (retryLater
                            ? "will be tried again within 15 minutes."
                            : "has stopped trying until the branch moves.")
                        + " Last error: \(detail)",
                    permanent: true)
            case .conflictsUnresolved(let prompts):
                return AutoRebaseState(
                    phase: .blocked, reason: reason,
                    message: "Crow asked the agent to resolve this PR's merge conflicts "
                        + "\(prompts) times and the branch still conflicts at the same commit. "
                        + "Crow has stopped asking. Resolve them yourself, or click "
                        + "Rebase & Fix Conflicts to ask the agent again.",
                    permanent: true)
            case .waitingOnModernize(let since, let asked):
                // `.stalled`, not `.blocked`: nothing is wrong yet, and a
                // `.blocked` verdict would fire the "Rebase stuck" notification.
                // The agent's report says what it decided.
                let ask = asked
                    ? "so Crow asked the agent to run /crow-catch-up on it and decide whether it still belongs."
                    : "so Crow will ask the agent to run /crow-catch-up on it, and decide whether it still "
                        + "belongs, once the agent can take a message."
                return AutoRebaseState(
                    phase: .stalled, reason: reason,
                    message: "Crow didn't update this PR: its branch has gone without the base's newer "
                        + "commits since \(Self.day(since)), longer than the modernize limit, \(ask) "
                        + "Auto-rebase resumes once the branch gets a new commit.",
                    permanent: false)
            }
        }

        /// `yyyy-MM-dd` in UTC: a stable day for the chip, whatever the
        /// daemon's locale.
        static func day(_ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.string(from: date)
        }

        private static func message(
            for reason: AutoRebaseDeferReason, count: Int, stuck: Bool
        ) -> String {
            switch (reason, stuck) {
            case (.dirtyWorktree, false):
                "Crow can't rebase this branch onto its base: the worktree has uncommitted "
                    + "changes. It will retry once the tree is clean."
            case (.dirtyWorktree, true):
                "Crow has tried to rebase this branch \(count) times and the worktree still "
                    + "has uncommitted changes. Commit or stash them — retrying won't clear it."
            case (.outOfSyncAhead, false):
                "Crow can't rebase this branch onto its base: it has local commits the remote "
                    + "doesn't, and a force-push would publish them. Push or drop them and "
                    + "Crow will retry."
            case (.outOfSyncAhead, true):
                "Crow has tried to rebase this branch \(count) times; it still has local "
                    + "commits the remote doesn't, so a force-push would publish unpushed "
                    + "work. Push or drop them yourself."
            case (.outOfSyncDiverged, false):
                "Crow can't rebase this branch onto its base: it and the remote have both "
                    + "moved, so a force-push would revert remote commits. Reconcile them and "
                    + "Crow will retry."
            case (.outOfSyncDiverged, true):
                "Crow has tried to rebase this branch \(count) times; it and the remote have "
                    + "both moved, so any force-push would revert remote commits. Reconcile "
                    + "them by hand — Crow will not."
            case (.modernizePromptNotSent, false):
                "Crow didn't update this PR: it has gone longer than the modernize limit without "
                    + "its base's newer commits, and Crow couldn't ask the agent to run "
                    + "/crow-catch-up on it (no agent terminal, or it isn't ready). It will try again."
            case (.modernizePromptNotSent, true):
                "Crow has tried \(count) times to ask the agent to run /crow-catch-up on this old "
                    + "PR and couldn't reach it, so the branch stays as it is. Start the session's "
                    + "agent, run /crow-catch-up with the PR's URL yourself, or set modernizeAfterDays to 0."
            }
        }
    }

    /// PRs already announced as stuck, keyed `"<url>\n<reason>"`. A wedged
    /// deferral re-publishes its verdict on every poll forever, so without this
    /// the escalation is a chime every 15 minutes. Mirrors
    /// ``autoMergeBlockNotified``, including keying on the reason so a branch
    /// that moves from `ahead` to `diverged` announces itself again.
    private var autoRebaseStuckNotified: Set<String> = []

    /// Consecutive `.failed` rebase attempts per head-key, so a transient git
    /// failure (fetch flake, rejected lease, unreachable base) is retried a
    /// bounded number of times rather than either stalling forever or
    /// hot-looping on a genuinely-broken config. Cleared on any non-failure
    /// outcome. In-memory only. Internal for `@testable` tests.
    var autoRebaseFailureCounts: [String: Int] = [:]

    /// Fork-PR heads the watcher is leaving alone because GitHub doesn't say
    /// the base requires a rebase (#1590), keyed like `autoRebaseAttempted`
    /// with the `mergeable/mergeStateStatus` pair it last logged. Only makes
    /// the `skipped:` line once per head and GitHub state rather than once a
    /// poll. In-memory only. Internal for `@testable` tests.
    var autoRebaseCrossRepoSkips: [String: String] = [:]

    /// Heads left alone because they are only behind and nothing is about to
    /// merge them (crow#1972), keyed like `autoRebaseAttempted`, whose key
    /// stays set while the head is held. See ``shouldRecheckHold(_:pr:onHold:mergeExpected:now:)``
    /// for what re-arms it. In-memory only. Internal for `@testable` tests.
    var autoRebaseHolds: [String: BehindOnlyHold] = [:]

    /// Why a PR that is only behind is left alone. Raw values are grep-stable:
    /// they are written verbatim to the automation log.
    enum BehindOnlyHoldReason: String {
        /// The PR is on Hold, so Crow never merges it.
        case onHold = "hold-behind-only"
        /// The base branch merges PRs that are behind it.
        case upToDateNotRequired = "up-to-date-not-required"
        /// The merge train acts in the repo, and updates the PR when its turn
        /// comes (crow#1983).
        case mergeTrain = "merge-train"
    }

    /// A held head: why, what was true when it was last looked at, and when it
    /// is due again. Kept while a re-check runs, so one that fails partway
    /// (a `gh` error, a failed fetch) is followed by another. Dropped once an
    /// attempt gets past the hold: updated, handed off, or already on base.
    struct BehindOnlyHold: Equatable {
        let reason: BehindOnlyHoldReason
        var onHold: Bool
        var mergeExpected: Bool
        var onTrain = false
        var hostConflict = false
        var hostBehind = false
        var recheckAt: Date
    }

    /// The up-to-date rule per base branch, keyed `"<repo URL>\n<base>"`. A
    /// task, so PRs of one base probed in the same poll share one read. A read
    /// that found no answer is kept as long as one that did; one that failed,
    /// only for ``baseRuleRetryInterval``. Internal for `@testable` tests.
    var baseUpToDateRules: [String: (read: Task<Bool?, Never>, expiresAt: Date)] = [:]

    /// How long a failed read of the up-to-date rule is kept: about one poll,
    /// so that poll's PRs share it and the next one asks again. While it
    /// stands, PRs that are only behind are pushed.
    nonisolated static let baseRuleRetryInterval: TimeInterval = 60

    /// Max consecutive `.failed` auto-rebase attempts per head state before
    /// the watcher gives up until the head commit changes.
    nonisolated static let maxAutoRebaseFailureRetries = 3

    /// Most merge-conflict prompts Crow types into a session for one PR head
    /// before it stops prompting and tells a human instead (CROW-1453).
    ///
    /// The durable hand-off record already keeps a partial poll or a `crowd`
    /// restart from re-dispatching a head it has handed off, so in practice
    /// a head gets one prompt. The cap is the backstop for any path that still
    /// re-arms the in-memory latch: an agent that can't resolve the conflict
    /// (an approved PR, a failing `git fetch`) gets two prompts and then a
    /// person, never the 637 one session received.
    nonisolated static let maxConflictHandoffsPerHead = 2

    /// What to do with a rebase that conflicted, given how many prompts this
    /// head has already had.
    enum ConflictHandoffDecision: Equatable {
        /// Type the `.fixConflicts` prompt; `number` is this prompt's 1-based
        /// count for the head.
        case prompt(number: Int)
        /// Don't prompt again; raise `autoRebaseStuck` instead.
        case escalate(promptsSent: Int)
    }

    /// Pure so the cap is unit-testable without an `IssueTracker` or git.
    nonisolated static func conflictHandoffDecision(promptsSentForHead sent: Int) -> ConflictHandoffDecision {
        sent < maxConflictHandoffsPerHead ? .prompt(number: sent + 1) : .escalate(promptsSent: sent)
    }

    /// Whether a head whose base started moving on without it at
    /// `baseBehindSince` is old enough to go to `/crow-catch-up` instead of
    /// being updated (crow#1811). Strictly older than `afterDays` whole days;
    /// `afterDays <= 0` is the check turned off. Pure so the threshold is
    /// unit-testable without git or a clock.
    nonisolated static func isModernizeDue(baseBehindSince: Date, afterDays: Int, now: Date) -> Bool {
        afterDays > 0 && now.timeIntervalSince(baseBehindSince) > TimeInterval(afterDays) * 86_400
    }

    /// Backoff bounds for deferred auto-rebase attempts. The base matches one
    /// board poll so the first retry is immediate-ish; the cap keeps a
    /// permanently stuck branch to ~4 attempts an hour.
    nonisolated static let autoRebaseDeferralBaseDelay: TimeInterval = 60
    nonisolated static let autoRebaseDeferralMaxDelay: TimeInterval = 900

    /// Consecutive deferrals of the same reason before the watcher stops
    /// backing off quietly and tells a human (#944).
    ///
    /// 5 is not arbitrary: it is the first count at which
    /// `autoRebaseDeferralBackoff` saturates at `autoRebaseDeferralMaxDelay`
    /// (60 · 2⁴ = 960, capped to 900) — roughly 30 minutes and four failed
    /// retries in. Below it Crow is genuinely "waiting a bit longer"; from here
    /// on it asks the same question every 15 minutes and gets the same answer,
    /// which is exactly the state nobody found out about. A test pins it to the
    /// backoff curve so the two can't drift apart.
    nonisolated static let autoRebaseStuckDeferralThreshold = 5

    // MARK: - Auto-Rebase Watcher (CROW-318)

    /// Decide whether `pr` is worth *looking at* — a candidate filter, not an
    /// answer. Pure so unit tests can exercise it without an `IssueTracker`.
    ///
    /// This deliberately does **not** try to decide whether the branch is
    /// behind. `mergeStateStatus` is GitHub's single-valued summary of why the
    /// merge button isn't green, not a set of flags: it reports the
    /// highest-priority reason, so a PR that is behind base *and* anything else
    /// reports the other value. `BLOCKED` (required review pending) masks
    /// `BEHIND`, and so do `DIRTY`, `DRAFT` and `UNKNOWN` — which meant the
    /// watcher never saw the single most common shape, a PR drifting behind its
    /// base while it waits for a reviewer (#944). Git is the only thing that
    /// actually knows, so `attemptRebase` asks it (`GitManager.behindBase`) and
    /// a PR that needs nothing costs one `fetch` per head state.
    ///
    /// Unlike `shouldAttemptAutoMerge` there is **no label requirement**, and
    /// review state and draft-ness are irrelevant — a rebase doesn't need
    /// approval, and the operation is a rebase-onto-base + `--force-with-lease`
    /// on the session's own branch, never a merge. Three consequences worth
    /// naming, because they are decisions and not accidents:
    ///
    /// - **Drafts stay eligible**, as they have been since CROW-318. A draft's
    ///   `mergeStateStatus` is *always* `DRAFT`, so behind-ness was masked
    ///   permanently — drafts are exactly where long-lived Crow branches rot.
    ///   They remain excluded from auto-*merge* by `shouldAttemptAutoMerge`'s
    ///   own draft guard, so nothing here can merge one.
    /// - **Every open GitLab MR becomes a candidate.** `PRRecord`'s
    ///   `mergeStateStatus` defaults to `"UNKNOWN"` and `GitLabCodeBackend`
    ///   never populates it. MRs do fall behind and nothing else handles them,
    ///   so this is wanted — and it is bounded to one probe per head.
    /// - **`UNKNOWN` costs one probe per push** while GitHub recomputes
    ///   mergeability. That is the price of no longer being permanently blind
    ///   to a mid-recompute PR.
    ///
    /// Crow-authorship and per-head loop-safety are enforced by the caller.
    nonisolated static func shouldAttemptAutoRebase(pr: ViewerPR) -> Bool {
        guard pr.state == "OPEN" else { return false }
        // The `CONFLICTING` disjunct is subsumed by `!= CLEAN` (a PR cannot be
        // both), but kept: it costs nothing and survives a provider that
        // populates one field and not the other.
        return pr.mergeStateStatus != "CLEAN" || pr.mergeable == "CONFLICTING"
    }

    /// Why a fork PR should be left alone this poll, or `nil` to proceed
    /// (#1590). Same-repo PRs always get `nil`: their policy is unchanged.
    ///
    /// Each force-push to a PR opened against someone else's repository
    /// restarts that project's CI and, for a first-time contributor, asks a
    /// maintainer to approve the workflows again. So a fork PR is rebased only
    /// when GitHub says the base *requires* it — `CONFLICTING`, or `BEHIND`
    /// under a "require branches to be up to date" rule — never just because
    /// git counts it behind a fast-moving base, and never on the
    /// "behind-check inconclusive" path. `BLOCKED` + `MERGEABLE` (waiting on a
    /// review or on workflow approval) is exactly the shape that must not be
    /// pushed. Pure so the policy is unit-testable without an `IssueTracker`.
    nonisolated static func crossRepoRebaseSkipReason(pr: ViewerPR) -> String? {
        guard pr.isCrossRepository else { return nil }
        // Checked first, whatever GitHub says: GitHub reports no head
        // repository once the fork is deleted, and GitLab names it only by id
        // (and never populates the merge state). Without a URL there is
        // nowhere to fetch the head from — and `origin` is the one place it is
        // known not to be.
        guard !pr.headRepoURL.isEmpty else { return "fork-head-repository-unknown" }
        guard pr.mergeable == "CONFLICTING" || pr.mergeStateStatus == "BEHIND" else {
            return "fork-pr-rebase-not-required"
        }
        return nil
    }

    /// Whether GitHub says `pr` conflicts with its base.
    nonisolated static func hostReportsConflict(pr: ViewerPR) -> Bool {
        pr.mergeable == "CONFLICTING" || pr.mergeStateStatus == "DIRTY"
    }

    /// Why a PR that is behind its base, with no conflict, should be left
    /// alone, or `nil` to update it (crow#1972). Every push restarts the PR's
    /// CI, so it has to be for a PR that needs it:
    ///
    /// - **Hold**: Crow never merges it, so it waits (crow#1977).
    /// - **`onTrain`**: the merge train updates it, or nobody does (crow#1983).
    /// - **`mergeExpected`** (Ship): always updated.
    /// - **Otherwise**: only an explicit `false` from the host holds it. `nil`
    ///   (the setting couldn't be read) updates it.
    nonisolated static func behindOnlyHoldReason(
        onHold: Bool, onTrain: Bool = false, mergeExpected: Bool, baseRequiresUpToDate: Bool?
    ) -> BehindOnlyHoldReason? {
        if onHold { return .onHold }
        if onTrain { return .mergeTrain }
        if mergeExpected { return nil }
        return baseRequiresUpToDate == false ? .upToDateNotRequired : nil
    }

    /// Whether a held head is due for another look: GitHub now reports a
    /// conflict, the PR's merge setting changed, the merge train took its repo
    /// over or gave it back, GitHub says `BEHIND` (it does so only when the base requires up-to-date
    /// branches) on a head held because the base didn't, or the re-check
    /// interval ran out. The clock is what finds a conflict on a host that
    /// doesn't report one, and a PR grown old enough for `/crow-catch-up`.
    ///
    /// Each of these counts once, when it differs from the last look: a head
    /// whose re-check keeps failing waits for the clock, not for every poll.
    nonisolated static func shouldRecheckHold(
        _ hold: BehindOnlyHold, pr: ViewerPR, onHold: Bool, onTrain: Bool = false, mergeExpected: Bool, now: Date
    ) -> Bool {
        now >= hold.recheckAt
            || (hostReportsConflict(pr: pr) && !hold.hostConflict)
            || hold.onHold != onHold
            || hold.mergeExpected != mergeExpected
            || hold.onTrain != onTrain
            || (hold.reason == .upToDateNotRequired && pr.mergeStateStatus == "BEHIND" && !hold.hostBehind)
    }

    /// Where `pr`'s head branch lives, for `GitManager` (#1590).
    nonisolated static func headRemote(for pr: ViewerPR) -> HeadRemote {
        guard pr.isCrossRepository, !pr.headRepoURL.isEmpty else { return .origin }
        return .fork(url: pr.headRepoURL, nameWithOwner: pr.headRepoNameWithOwner, expectedOid: pr.headRefOid)
    }

    /// Whether a session may be considered by the auto-rebase watcher at all.
    /// Pure so unit tests can exercise it without an `IssueTracker`. Crow never
    /// prompts a Manager about its PR (crow#2089): the operator asks it with
    /// the header's buttons. And review sessions exist to
    /// review someone else's PR — never rewrite the branch under review,
    /// regardless of the toggle (same policy as
    /// `AutoRespondCoordinator.shouldSkipReviewSession`, CROW-551).
    nonisolated static func sessionEligibleForAutoRebase(_ session: Session) -> Bool {
        !session.isManager && session.kind != .review
    }

    /// Per-refresh entry point for the auto-rebase watcher. Picks candidate
    /// (session, PR) pairs and kicks off one rebase attempt per head commit.
    /// No-op when `autoRespond.autoRebaseAndResolveConflicts` is off.
    func applyAutoRebase(viewerPRs: [ViewerPR]) {
        guard owner.autoRebaseAndResolveConflictsProvider() else {
            // Turning the watcher off must not leave verdicts behind — but do
            // this before the non-empty guard below, so a *failed poll* can't
            // masquerade as a toggle-off and wipe live chips.
            appState.autoRebaseState.removeAll()
            autoRebaseStuckNotified.removeAll()
            // Turning the setting off also forgets every conflict hand-off
            // (CROW-1453), so turning it back on starts each head's count again.
            clearConflictHandoffs { _ in true }
            // ...and every modernize hand-off (crow#1811).
            clearModernizeHandoffs { _ in true }
            return
        }
        // The modernize check (crow#1811). Read once per poll. With it off,
        // nothing it recorded may hold a head back: auto-rebase must behave
        // exactly as it did before the setting existed.
        let modernizeAfterDays = owner.modernizeAfterDaysProvider()
        if modernizeAfterDays <= 0 {
            clearModernizeHandoffs { _ in true }
            // ...nor may its chip stay up, saying the PR waits on something
            // that no longer holds it.
            if appState.autoRebaseState.values.contains(where: {
                $0.reason == AutoRebaseVerdict.waitingOnModernizeReason
            }) {
                appState.autoRebaseState = appState.autoRebaseState.filter {
                    $0.value.reason != AutoRebaseVerdict.waitingOnModernizeReason
                }
            }
        }
        guard !viewerPRs.isEmpty else { return }
        let byURL = Dictionary(viewerPRs.map { ($0.url, $0) }, uniquingKeysWith: IssueTracker.mergePRRecords)

        // Drop per-head bookkeeping for heads no longer in the poll, so these
        // maps don't grow for the lifetime of the daemon. Guarded by the
        // non-empty check above so a failed/empty poll can't wipe live state.
        // A PR that briefly drops out and returns is re-dispatched once, unless
        // it is a head already handed off for conflicts: that record is on the
        // PR link, not in these maps, so a partial poll can't forget it
        // (CROW-1453).
        let liveHeadKeys = Set(viewerPRs.map { "\($0.url)\n\($0.headRefOid)" })
        autoRebaseAttempted.formIntersection(liveHeadKeys)
        autoRebaseFailureCounts = autoRebaseFailureCounts.filter { liveHeadKeys.contains($0.key) }
        autoRebaseDeferrals = autoRebaseDeferrals.filter { liveHeadKeys.contains($0.key) }
        autoRebaseUpToDateHeads = autoRebaseUpToDateHeads.filter { liveHeadKeys.contains($0.key) }
        autoRebaseCrossRepoSkips = autoRebaseCrossRepoSkips.filter { liveHeadKeys.contains($0.key) }
        autoRebaseHolds = autoRebaseHolds.filter { liveHeadKeys.contains($0.key) }

        let now = owner.mergeIO.now()
        var dispatched = 0
        for session in appState.sessions where Self.sessionEligibleForAutoRebase(session) {
            guard let prLink = appState.links(for: session.id).first(where: { $0.linkType == .pr }) else { continue }
            guard !autoRebaseInFlight.contains(prLink.url) else { continue }
            guard let pr = byURL[prLink.url] else { continue }
            guard Self.shouldAttemptAutoRebase(pr: pr) else {
                // The PR stopped being a candidate — hand-rebased, merged, or
                // closed. This is the *only* recovery path (`attemptRebase`
                // never runs again for a non-candidate), so without the clear a
                // `blocked` chip would outlive its cause forever.
                publishAutoRebaseVerdict(nil, session: session, pr: pr)
                // A merged or closed PR's conflict hand-off is finished, and so
                // is its modernize hand-off.
                if pr.state != "OPEN", prLink.autoRebaseConflictHandoff != nil {
                    setConflictHandoff(nil, sessionID: session.id, linkID: prLink.id)
                }
                if pr.state != "OPEN", prLink.autoRebaseModernizeHandoff != nil {
                    setModernizeHandoff(nil, sessionID: session.id, linkID: prLink.id)
                }
                continue
            }

            let key = "\(prLink.url)\n\(pr.headRefOid)"

            // A hand-off recorded for an older head means nothing now: the
            // branch moved, so this head gets its own prompts (CROW-1453).
            if let handoff = prLink.autoRebaseConflictHandoff, handoff.headRefOid != pr.headRefOid {
                setConflictHandoff(nil, sessionID: session.id, linkID: prLink.id)
            }
            // A modernize hand-off for an older head (crow#1811). If the agent
            // was asked, the new head is its answer, from a MODERNIZE push or
            // work pushed after REWORK: keep the record, so `attemptRebase`
            // updates this head normally instead of asking again. If the
            // prompt never reached the agent, nobody was asked: drop the
            // record, and this head gets its own hand-off.
            if let handoff = prLink.autoRebaseModernizeHandoff, handoff.headRefOid != pr.headRefOid {
                if !handoff.promptSent {
                    setModernizeHandoff(nil, sessionID: session.id, linkID: prLink.id)
                }
                // Its chip waited for exactly this. Take it down now: an
                // attempt that ends in a skip publishes nothing to replace it.
                if appState.autoRebaseState[session.id]?.reason == AutoRebaseVerdict.waitingOnModernizeReason {
                    publishAutoRebaseVerdict(nil, session: session, pr: pr)
                }
            }

            // A fork PR GitHub doesn't say needs a rebase is left alone, before
            // anything is latched — so the poll that sees it turn CONFLICTING
            // or BEHIND dispatches it with no re-arming needed (#1590).
            if let skip = Self.crossRepoRebaseSkipReason(pr: pr) {
                publishAutoRebaseVerdict(nil, session: session, pr: pr)
                let seen = "\(pr.mergeable)/\(pr.mergeStateStatus)"
                if autoRebaseCrossRepoSkips.updateValue(seen, forKey: key) != seen {
                    CrowLog.automation(
                        "auto-rebase: #\(pr.number) skipped:\(skip) "
                        + "(head \(pr.headRepoNameWithOwner.isEmpty ? "unknown" : pr.headRepoNameWithOwner), "
                        + "github: \(pr.mergeStateStatus)/\(pr.mergeable))")
                }
                continue
            }
            autoRebaseCrossRepoSkips[key] = nil

            // Precedence: when auto-merge is also enabled and this PR is a
            // crow:merge BEHIND candidate, let auto-merge's `gh pr update-branch`
            // own bringing it up to date so the two watchers don't fight over
            // the same branch.
            //
            // Yield only while auto-merge *can still act* — actively trying
            // (`owner.autoMergeInFlight`) or not yet out of attempts. Before #944
            // this yielded unconditionally, so once auto-merge burned its
            // one-shot `owner.autoUpdateBranchAttempted` key and gave up, nobody
            // fixed the branch at all. The in-flight disjunct is load-bearing:
            // `owner.autoUpdateBranchAttempted.insert` happens *before* the async
            // attempt and `applyAutoMerge` runs immediately before this in the
            // same poll, so `!contains` alone is already false in the very poll
            // auto-merge dispatched.
            if owner.autoMergeWatcherEnabledProvider(),
               IssueTracker.shouldUpdateBranchBeforeMerge(pr: pr, session: session),
               owner.autoMergeInFlight.contains(prLink.url) || !owner.autoUpdateBranchAttempted.contains(key) {
                // One piece of work, one chip: auto-merge owns this branch's
                // verdict while it's the one acting on it.
                publishAutoRebaseVerdict(nil, session: session, pr: pr)
                continue
            }

            // This head's conflicts are already with the agent. The durable
            // record outranks the in-memory latch, which a restart, a partial
            // poll or the up-to-date re-check below can each clear; any of
            // those used to rebase the same head again, conflict again, and
            // type the same prompt again (CROW-1453). Re-latch instead.
            if let handoff = prLink.autoRebaseConflictHandoff, handoff.headRefOid == pr.headRefOid {
                if autoRebaseAttempted.insert(key).inserted {
                    CrowLog.automation(
                        "auto-rebase: #\(pr.number) skipped:conflicts-already-handed-off "
                        + "(\(handoff.prompts)/\(Self.maxConflictHandoffsPerHead) prompts for this head)")
                }
                continue
            }

            // This head went to `/crow-catch-up` (crow#1811). Its verdict may
            // be REWORK or CLOSE, which push nothing, so the head stays put;
            // updating it anyway is the mechanical rebase the hand-off argued
            // against. The durable record outranks the in-memory latch, as
            // above, so a restart doesn't hand it off again either.
            //
            // A prompt that is only held lives in memory. While the
            // coordinator still has it, wait for it. Once it is gone without
            // reaching the agent (a restart, or the coordinator dropped it),
            // nobody was asked: drop the record and hand the head off again.
            if modernizeAfterDays > 0,
               let handoff = prLink.autoRebaseModernizeHandoff, handoff.headRefOid == pr.headRefOid {
                if handoff.promptSent || owner.modernizePromptQueuedProvider(session.id, pr.url) {
                    publishAutoRebaseVerdict(
                        .waitingOnModernize(since: handoff.baseBehindSince, asked: handoff.promptSent),
                        session: session, pr: pr)
                    if autoRebaseAttempted.insert(key).inserted {
                        CrowLog.automation(
                            "auto-rebase: #\(pr.number) skipped:waiting-on-modernize "
                            + "(handed off \(AutoRebaseVerdict.day(handoff.handedOffAt)) for this head"
                            + "\(handoff.promptSent ? "" : ", prompt held for the agent"))")
                    }
                    continue
                }
                setModernizeHandoff(nil, sessionID: session.id, linkID: prLink.id)
                autoRebaseAttempted.remove(key)
                CrowLog.automation(
                    "auto-rebase: #\(pr.number) modernize prompt was held and is gone without reaching "
                    + "the agent (a restart drops held prompts); handing this head off again")
            }

            // A head we latched as "already on base" is probed again once
            // GitHub's view of it changes OR the re-check interval elapses.
            // The clock is the important one: the base moving is invisible in
            // both `headRefOid` and `mergeStateStatus` (BLOCKED outranks
            // BEHIND and stays BLOCKED), so without it a PR first seen
            // up-to-date-but-BLOCKED would wait for approval before anyone
            // looked again — the exact serialization #944 removes. Both gates
            // keep the cost bounded, so a persistent git/GitHub disagreement
            // re-probes on the interval rather than every poll.
            if let seen = autoRebaseUpToDateHeads[key],
               Self.shouldRecheckUpToDateHead(seen, currentStatus: pr.mergeStateStatus, now: now) {
                autoRebaseUpToDateHeads[key] = AutoRebaseUpToDateHead(
                    mergeStateStatus: pr.mergeStateStatus,
                    recheckAt: now.addingTimeInterval(Self.autoRebaseUpToDateRecheckInterval))
                autoRebaseAttempted.remove(key)
            }

            // A head held as only behind (crow#1972) is looked at again once
            // something that decided the hold changes, or on the clock. The
            // record stays, brought up to date, as for an up-to-date head
            // above: if this attempt fails partway, nothing else would re-arm
            // the head (PR #2000 review).
            if var hold = autoRebaseHolds[key] {
                let merge = mergeOutlook(session: session)
                let onTrain = owner.actingTrain(forPR: pr.url) != nil
                if Self.shouldRecheckHold(
                    hold, pr: pr, onHold: merge.onHold, onTrain: onTrain, mergeExpected: merge.expected, now: now) {
                    hold.onHold = merge.onHold
                    hold.onTrain = onTrain
                    hold.mergeExpected = merge.expected
                    hold.hostConflict = Self.hostReportsConflict(pr: pr)
                    hold.hostBehind = pr.mergeStateStatus == "BEHIND"
                    hold.recheckAt = now.addingTimeInterval(Self.autoRebaseUpToDateRecheckInterval)
                    autoRebaseHolds[key] = hold
                    autoRebaseAttempted.remove(key)
                }
            }

            // A deferral re-arms `autoRebaseAttempted`, so the backoff window is
            // what actually paces retries for a head that keeps deferring.
            if let deferral = autoRebaseDeferrals[key], now < deferral.retryAt { continue }
            guard !autoRebaseAttempted.contains(key) else { continue }
            autoRebaseAttempted.insert(key)
            autoRebaseInFlight.insert(prLink.url)
            dispatched += 1
            CrowLog.automation("auto-rebase: dispatched #\(pr.number) (\(pr.mergeStateStatus), mergeable=\(pr.mergeable))")
            let capturedSession = session
            owner.mergeIO.spawn { [weak self] in await self?.attemptRebase(session: capturedSession, pr: pr) }
        }
        if dispatched == 0 {
            // Hourly, not per-poll: an idle-but-enabled watcher is the steady
            // state, and one line per 60s would rotate the interesting entries
            // out of the log (review #787).
            if lastAutoRebaseIdleLogAt.map({ now.timeIntervalSince($0) >= 3600 }) ?? true {
                lastAutoRebaseIdleLogAt = now
                CrowLog.automation("auto-rebase: enabled, no candidates this poll")
            }
        } else {
            // A live dispatch means the next idle stretch is worth reporting.
            lastAutoRebaseIdleLogAt = nil
        }
    }

    /// Whether a `.failed` rebase should be retried on the next poll given how
    /// many consecutive failures this head state has already seen. Pure so the
    /// retry policy is unit-testable without an `IssueTracker`.
    nonisolated static func shouldRetryFailedRebase(failureCount: Int) -> Bool {
        failureCount < maxAutoRebaseFailureRetries
    }

    /// Whether a deferral that has recurred this many times should escalate
    /// from `.stalled` to `.blocked` and notify. Pure so the policy is
    /// unit-testable without an `IssueTracker`, matching
    /// `shouldRetryFailedRebase`.
    ///
    /// Escalating is **not** giving up: past the threshold the deferral keeps
    /// retrying at the backoff cap, so whatever a human does to unwedge the
    /// branch is picked up on the next cycle with nothing to re-arm. Do not
    /// "fix" this into a give-up — the whole point is that #944's dead-end was
    /// silent, not that it was persistent.
    nonisolated static func shouldEscalateDeferral(deferralCount: Int) -> Bool {
        deferralCount >= autoRebaseStuckDeferralThreshold
    }

    /// How long to wait before re-attempting a deferred auto-rebase, given how
    /// many consecutive times this head state has already deferred. Doubles
    /// from one poll interval up to a 15-minute cap.
    ///
    /// A deferral re-arms the per-head key, so without a delay a permanently
    /// stuck branch (unpushed commits, a long-running agent edit) re-dispatched
    /// a `git fetch` and a bare `dispatched` log line every single poll (#889).
    /// The first retry still lands on the very next poll, so the common
    /// transient case — an agent mid-edit — recovers as promptly as before.
    /// Pure so the policy is unit-testable without an `IssueTracker`.
    nonisolated static func autoRebaseDeferralBackoff(deferralCount: Int) -> TimeInterval {
        let doublings = max(0, min(deferralCount - 1, 16))
        return min(autoRebaseDeferralBaseDelay * pow(2, Double(doublings)), autoRebaseDeferralMaxDelay)
    }

    /// Locate the session's primary worktree, verify Crow authorship, hand a
    /// head whose base has moved on without it for longer than
    /// `modernizeAfterDays` to `/crow-catch-up` instead (crow#1811), leave
    /// one that is only behind alone when nothing is about to merge it
    /// (crow#1972), then bring it up to date with the session's
    /// `PRUpdateStrategy`: rebase onto base and force-push, or (`.merge`, CROW-1544) update-branch / merge the
    /// base in and push without force. On conflicts, fire
    /// `onAutoRebaseConflicts` so the caller hands resolution to Claude.
    /// Transient outcomes (dirty tree, out-of-sync branch, bounded failures)
    /// un-set the per-head key so a later poll retries; deferrals additionally
    /// stamp a backoff deadline. Every outcome — including the early skips —
    /// writes exactly one line to the automation log, so a `dispatched` line is
    /// always paired with the reason it did or didn't rebase (#889).
    private func attemptRebase(session: Session, pr: ViewerPR) async {
        let headKey = "\(pr.url)\n\(pr.headRefOid)"
        defer { autoRebaseInFlight.remove(pr.url) }

        // Cheap local checks first — a completed/archived session may still
        // carry an open `.pr` link with no worktree to rebase into, and unlike
        // auto-merge there's no label gate, so avoid spending a backend call
        // (Crow-authorship) before discovering there's nothing to do.
        let worktrees = appState.worktrees(for: session.id)
        guard let primary = worktrees.first(where: { $0.isPrimary }) ?? worktrees.first,
              !primary.isMainRepoCheckout,
              primary.branch == pr.headRefName else {
            CrowLog.automation(
                "auto-rebase: #\(pr.number) skipped:no-usable-worktree "
                + "(no worktree, main-repo checkout, or branch != \(pr.headRefName))")
            return
        }

        // Ask git whether there is anything to do, before spending a provider
        // API call finding out who authored the PR. `shouldAttemptAutoRebase`
        // is only a candidate filter now (#944) — GitHub's `mergeStateStatus`
        // masks behind-ness behind BLOCKED/DIRTY/DRAFT/UNKNOWN — so this probe
        // is what keeps the widened candidate set from multiplying backend
        // calls. It is the same "cheap local checks first" rule as above.
        // Same-repo heads come from `origin`; a fork head from the fork, by
        // URL (#1590). Fetching a fork PR's branch from `origin` can never
        // succeed, and used to burn every retry and end as `autoRebaseStuck`.
        let head = Self.headRemote(for: pr)
        var knownBehind = false
        switch await owner.mergeIO.git.behindBase(
            worktreePath: primary.worktreePath,
            branch: primary.branch,
            baseBranch: pr.baseRefName,
            head: head
        ) {
        case .headUnavailable(let msg):
            recordRebaseSkip(headKey: headKey, session: session, pr: pr,
                             reason: RebaseSkipReason.headRefMissing.rawValue, detail: msg)
            return
        case .upToDate:
            recordRebaseNoOp(headKey: headKey, session: session, pr: pr, source: "pre-check")
            return
        case .timedOut(let msg):
            // One failed attempt, for the bounded retries below. Not a fall
            // through: the rebase's own fetch would wait just as long again.
            applyUpdateOutcome(.failed(msg), headKey: headKey, session: session, pr: pr)
            return
        case .unknown(let msg):
            // Fall through on purpose: `rebaseOntoBase` re-runs the same
            // commands and will report a real `.failed`, which feeds the
            // bounded-retry counter. Incrementing it here too would count one
            // underlying failure twice per attempt.
            CrowLog.automation(
                "auto-rebase: #\(pr.number) behind-check inconclusive, attempting anyway: \(msg)")
        case .behind(let count):
            knownBehind = true
            CrowLog.automation(
                "auto-rebase: #\(pr.number) behind base by \(count) "
                + "(github: \(pr.mergeStateStatus)/\(pr.mergeable))")
        }

        guard let backend = owner.codeBackend(for: session) else {
            CrowLog.automation("auto-rebase: #\(pr.number) skipped:no-backend")
            return
        }
        guard await owner.prHasCrowAuthoredCommit(pr: pr, backend: backend) else {
            CrowLog.automation("auto-rebase: #\(pr.number) skipped:no-crow-session-trailer")
            return
        }

        // A clean rebase doesn't prove an old PR still belongs (crow#1811).
        // When the base has been moving on without this head for longer than
        // `modernizeAfterDays`, ask the agent to decide first (MODERNIZE,
        // REWORK or CLOSE) and don't update the branch. Read from the refs
        // `behindBase` just fetched. No answer from git is not an answer:
        // update as before rather than hold a PR back on a guess.
        //
        // Same-repo heads only. `/crow-catch-up` records and pushes the
        // branch on `origin`; a fork head lives elsewhere, and is updated
        // only when GitHub says the base requires it (#1590), as before.
        let modernizeAfterDays = owner.modernizeAfterDaysProvider()
        if modernizeAfterDays > 0, case .origin = head {
            switch await owner.mergeIO.git.baseBehindSince(
                worktreePath: primary.worktreePath,
                branch: primary.branch,
                baseBranch: pr.baseRefName,
                head: head
            ) {
            case .since(let since)
                where Self.isModernizeDue(baseBehindSince: since, afterDays: modernizeAfterDays, now: owner.mergeIO.now()):
                // The agent was already asked about this PR, at an earlier
                // head, and this head came after: it is the answer. Update it
                // normally rather than ask once per push (crow#1811 review).
                if let asked = modernizeHandoff(sessionID: session.id, prURL: pr.url),
                   asked.promptSent, asked.headRefOid != pr.headRefOid {
                    CrowLog.automation(
                        "auto-rebase: #\(pr.number) modernize already asked for this PR "
                        + "(head \(asked.headRefOid.prefix(12)), \(AutoRebaseVerdict.day(asked.handedOffAt))); "
                        + "not asking again for this later head")
                } else {
                    handleModernizeDue(
                        headKey: headKey, session: session, pr: pr,
                        baseBehindSince: since, afterDays: modernizeAfterDays)
                    return
                }
            case .unknown(let msg):
                CrowLog.automation(
                    "auto-rebase: #\(pr.number) modernize-check inconclusive, updating anyway: \(msg)")
            case .since, .notBehind:
                break
            }
        }

        // After the modernize check, so an old PR on Hold still goes to it.
        // Only when git answered: after a failed fetch nothing says the PR is
        // merely behind, and a hold would hide the failure from the retry
        // count and "Rebase stuck" (PR #2000 review). Where the merge train acts
        // it is held all the same: only a conflict is this watcher's there.
        if knownBehind || owner.actingTrain(forPR: pr.url) != nil {
            if await holdIfOnlyBehind(
                headKey: headKey, session: session, pr: pr, backend: backend,
                worktreePath: primary.worktreePath, branch: primary.branch, head: head) { return }
            // No longer held: from here the head follows the ordinary rules.
            autoRebaseHolds[headKey] = nil
        }

        let outcome: RebaseOutcome
        switch owner.prUpdateStrategyProvider(session) {
        case .rebase:
            outcome = await owner.mergeIO.git.rebaseOntoBase(
                worktreePath: primary.worktreePath,
                branch: primary.branch,
                baseBranch: pr.baseRefName,
                head: head
            )
        case .merge:
            outcome = await updateByMerging(
                session: session, pr: pr, backend: backend,
                worktreePath: primary.worktreePath, branch: primary.branch, head: head)
        }
        applyUpdateOutcome(outcome, headKey: headKey, session: session, pr: pr)
    }

    /// Whether the session's PR is on Hold, and whether it is set to Ship: what
    /// decides if a PR that is only behind is worth a push (crow#1972).
    private func mergeOutlook(session: Session) -> (onHold: Bool, expected: Bool) {
        let mode = owner.autonomy(for: session)?.mode
        return (mode == .hold, mode == .ship)
    }

    /// Leave `pr` alone when it is behind without conflicts and nothing is
    /// about to merge it (crow#1972). Returns whether it was held. A PR that
    /// conflicts, or that git can't clear of conflicts, is never held.
    private func holdIfOnlyBehind(
        headKey: String, session: Session, pr: ViewerPR, backend: CodeBackend,
        worktreePath: String, branch: String, head: HeadRemote
    ) async -> Bool {
        guard !Self.hostReportsConflict(pr: pr) else { return false }
        // The operator may have changed the setting while git was fetching.
        let current = appState.sessions.first { $0.id == session.id } ?? session
        let merge = mergeOutlook(session: current)
        var requiresUpToDate: Bool?
        if !merge.onHold, !merge.expected, owner.actingTrain(forPR: pr.url) == nil {
            requiresUpToDate = await baseRequiresUpToDate(pr: pr, backend: backend)
        }
        let onTrain = owner.actingTrain(forPR: pr.url) != nil
        guard let reason = Self.behindOnlyHoldReason(
            onHold: merge.onHold, onTrain: onTrain, mergeExpected: merge.expected,
            baseRequiresUpToDate: requiresUpToDate) else { return false }

        if pr.mergeable != "MERGEABLE" {
            switch await owner.mergeIO.git.mergeConflictsWithBase(
                worktreePath: worktreePath, branch: branch, baseBranch: pr.baseRefName, head: head
            ) {
            case .clean: break
            case .conflicts: return false
            case .unknown(let msg):
                CrowLog.automation(
                    "auto-rebase: #\(pr.number) conflict-check inconclusive, "
                    + "\(onTrain ? "leaving it to the merge train" : "updating anyway"): \(msg)")
                if !onTrain { return false }
            }
        }

        autoRebaseHolds[headKey] = BehindOnlyHold(
            reason: reason, onHold: merge.onHold, mergeExpected: merge.expected, onTrain: onTrain,
            hostBehind: pr.mergeStateStatus == "BEHIND",
            recheckAt: owner.mergeIO.now().addingTimeInterval(Self.autoRebaseUpToDateRecheckInterval))
        autoRebaseUpToDateHeads[headKey] = nil
        let why = switch reason {
        case .onHold: "behind without conflicts, and the PR is on Hold"
        case .upToDateNotRequired: "behind without conflicts, and \(pr.baseRefName) doesn't require up-to-date branches"
        case .mergeTrain: "no conflicts, and the merge train updates it when its turn comes"
        }
        recordRebaseSkip(headKey: headKey, session: session, pr: pr, reason: reason.rawValue, detail: why)
        return true
    }

    /// Whether `pr`'s base only merges up-to-date branches, or `nil` when that
    /// can't be read (crow#1972). GitHub reports `BEHIND` only when it does, so
    /// that answers without a read; other statuses can mask it (#944).
    private func baseRequiresUpToDate(pr: ViewerPR, backend: CodeBackend) async -> Bool? {
        if pr.mergeStateStatus == "BEHIND" { return true }
        let repoURL = pr.url.components(separatedBy: "/pull/").first ?? pr.url
        let key = "\(repoURL.lowercased())\n\(pr.baseRefName)"
        let now = owner.mergeIO.now()
        if let known = baseUpToDateRules[key], now < known.expiresAt { return await known.read.value }
        let read = Task<Bool?, Never> { [weak self] in
            do {
                if let required = try await backend.baseRequiresUpToDateBranch(
                    prURL: pr.url, baseBranch: pr.baseRefName) { return required }
                CrowLog.automation(
                    "auto-rebase: can't tell whether \(repoURL) \(pr.baseRefName) requires up-to-date "
                    + "branches; updating its PRs that are behind")
            } catch {
                if let self {
                    baseUpToDateRules[key]?.expiresAt = owner.mergeIO.now()
                        .addingTimeInterval(Self.baseRuleRetryInterval)
                }
                CrowLog.automation(
                    "auto-rebase: couldn't read whether \(repoURL) \(pr.baseRefName) requires up-to-date "
                    + "branches; updating its PRs that are behind: \(error.localizedDescription.prefix(200))")
            }
            return nil
        }
        baseUpToDateRules = baseUpToDateRules.filter { now < $0.value.expiresAt }
        baseUpToDateRules[key] = (read, now.addingTimeInterval(Self.autoRebaseUpToDateRecheckInterval))
        return await read.value
    }

    /// `.merge` mode only: whether the host's "Update branch" (`gh pr
    /// update-branch`, a server-side merge of the base) is the way to bring
    /// `pr` up to date (CROW-1544). Only for a PR GitHub reports `MERGEABLE`,
    /// which is exactly "behind, no conflicts": `CONFLICTING` can't be updated
    /// that way, and `UNKNOWN` (GitHub still computing, or a GitLab MR, which
    /// never reports it) goes through the local merge, which finds out for
    /// itself. Pure so the policy is unit-testable.
    nonisolated static func mergeModeUsesUpdateBranch(
        pr: ViewerPR, capabilities: Set<CodeCapability>
    ) -> Bool {
        pr.mergeable == "MERGEABLE" && capabilities.contains(.updateBranch)
    }

    /// Bring `pr` up to date without rewriting its history (CROW-1544): the
    /// backend's `updateBranch` when GitHub says it is only behind, else a local
    /// `git merge origin/<base>` pushed without force. Neither path can force-push.
    ///
    /// The update-branch path claims the head in auto-merge's own per-head
    /// guard (`autoUpdateBranchAttempted`) before it calls the backend, so the
    /// two watchers can't both update one head: auto-merge runs first in each
    /// poll and skips a head already in that set, and auto-rebase only reaches
    /// here once auto-merge has yielded (the precedence block in
    /// `applyAutoRebase`). Internal so `@testable` tests can drive it with a fake
    /// backend and no git.
    func updateByMerging(
        session: Session, pr: ViewerPR, backend: CodeBackend,
        worktreePath: String, branch: String, head: HeadRemote
    ) async -> RebaseOutcome {
        guard Self.mergeModeUsesUpdateBranch(pr: pr, capabilities: backend.capabilities) else {
            CrowLog.automation(
                "auto-rebase: #\(pr.number) merge mode — merging \(pr.baseRefName) locally "
                + "(github: \(pr.mergeStateStatus)/\(pr.mergeable))")
            return await owner.mergeIO.git.mergeBaseIntoBranch(
                worktreePath: worktreePath, branch: branch, baseBranch: pr.baseRefName, head: head)
        }
        // Claimed before the `await`, so auto-merge can't update this head
        // while the call is in flight.
        let updateKey = "\(pr.url)\n\(pr.headRefOid)"
        owner.autoUpdateBranchAttempted.insert(updateKey)
        CrowLog.automation(
            "auto-rebase: #\(pr.number) merge mode — behind without conflicts, updating via update-branch")
        do {
            try await backend.updateBranch(prURL: pr.url)
            // Success keeps the claim: the head OID hasn't moved yet, and a
            // second update of this same head should wait for it to.
            return .mergedAndPushed
        } catch {
            // A failed update leaves `headRefOid` unchanged, so a claim kept
            // here would never clear: auto-merge (`AutoMergeController.swift`
            // per-head guard) would skip this head for good once auto-rebase
            // gives up. Release it, as auto-merge's own `attemptUpdateBranch`
            // does on failure; each watcher's own failure count still bounds
            // its retries.
            owner.autoUpdateBranchAttempted.remove(updateKey)
            return .failed("update-branch failed: \(error.localizedDescription.prefix(300))")
        }
    }

    /// Book-keep one update attempt's outcome: log it, publish or clear the
    /// chip, re-arm or latch the head, and fire the pushed / conflicts hooks.
    /// Shared by both strategies (CROW-1544). Internal so `@testable` tests can
    /// drive an outcome without git.
    func applyUpdateOutcome(_ outcome: RebaseOutcome, headKey: String, session: Session, pr: ViewerPR) {
        switch outcome {
        case .skipped(let reason, let detail):
            recordRebaseSkip(headKey: headKey, session: session, pr: pr,
                             reason: reason.rawValue, detail: detail)
        case .rebasedAndPushed:
            autoRebaseFailureCounts[headKey] = nil
            autoRebaseDeferrals[headKey] = nil
            clearModernizeHandoff(session: session, pr: pr)
            publishAutoRebaseVerdict(nil, session: session, pr: pr)
            let priorState = pr.mergeable == "CONFLICTING" ? "CONFLICTING" : "BEHIND"
            CrowLog.automation(
                "auto-rebase: #\(pr.number) rebased & force-pushed (was \(priorState), session \(session.id))")
            owner.onAutoRebasePushed?(session.id, pr.url, pr.number, .rebase)
        case .mergedAndPushed:
            autoRebaseFailureCounts[headKey] = nil
            autoRebaseDeferrals[headKey] = nil
            clearModernizeHandoff(session: session, pr: pr)
            publishAutoRebaseVerdict(nil, session: session, pr: pr)
            let priorState = pr.mergeable == "CONFLICTING" ? "CONFLICTING" : "BEHIND"
            CrowLog.automation(
                "auto-rebase: #\(pr.number) updated from base by merge & pushed without force "
                + "(was \(priorState), session \(session.id))")
            owner.onAutoRebasePushed?(session.id, pr.url, pr.number, .merge)
        case .alreadyUpToDate:
            // The base moved, or somebody pushed a rebase, between the
            // pre-check above and `rebaseOntoBase`'s own fetch. Same answer,
            // same bookkeeping — and crucially not `.rebasedAndPushed`, which
            // would announce a rebase that never happened.
            recordRebaseNoOp(headKey: headKey, session: session, pr: pr, source: "post-fetch")
        case .conflicts:
            handleRebaseConflicts(headKey: headKey, session: session, pr: pr)
        case .dirtyWorktree:
            // Transient (a Claude session is mid-edit). Re-arm so a later poll
            // retries once the tree is clean.
            deferRebase(headKey: headKey, reason: .dirtyWorktree, session: session, pr: pr)
        case .outOfSyncWithRemote(let divergence):
            // Transient: local has unpushed commits, or local and origin have
            // both moved. Either way a force-push would destroy work, so wait
            // for a human to reconcile and retry on a later poll. (A branch
            // that is merely behind is fast-forwarded by `rebaseOntoBase` and
            // never lands here — that was the #889 hot loop.)
            deferRebase(
                headKey: headKey,
                reason: divergence == .ahead ? .outOfSyncAhead : .outOfSyncDiverged,
                session: session,
                pr: pr)
        case .failed(let msg):
            // Transient git failures (fetch flake, rejected lease, unreachable
            // base) shouldn't silently stall the watcher until the head commit
            // changes. Retry a bounded number of times, then give up for this
            // head state to avoid hot-looping on a broken config.
            autoRebaseDeferrals[headKey] = nil
            let failures = (autoRebaseFailureCounts[headKey] ?? 0) + 1
            autoRebaseFailureCounts[headKey] = failures
            let willRetry = Self.shouldRetryFailedRebase(failureCount: failures)
            if willRetry { autoRebaseAttempted.remove(headKey) }
            let held = autoRebaseHolds[headKey] != nil
            // Stay quiet while retries remain — one flaky fetch is not news.
            publishAutoRebaseVerdict(
                willRetry ? nil : .gaveUp(attempts: failures, error: msg, retryLater: held),
                session: session, pr: pr)
            CrowLog.automation(
                "auto-rebase: #\(pr.number) failed (attempt \(failures)/"
                + "\(Self.maxAutoRebaseFailureRetries), "
                + "\(willRetry ? "will retry" : held ? "trying again within 15 minutes" : "giving up until head changes")): \(msg)")
        }
    }

    /// A rebase that stopped on conflicts: hand them to the agent, at most
    /// `maxConflictHandoffsPerHead` times per head, then escalate to a human
    /// (CROW-1453). Internal (not private) so `@testable` tests can drive the
    /// outcome without a real conflicting rebase.
    func handleRebaseConflicts(headKey: String, session: Session, pr: ViewerPR) {
        autoRebaseFailureCounts[headKey] = nil
        autoRebaseDeferrals[headKey] = nil
        // Without this, a head first latched as "already on base" re-armed
        // itself every `autoRebaseUpToDateRecheckInterval` and re-sent the
        // prompt every 15 minutes (CROW-1453).
        autoRebaseUpToDateHeads[headKey] = nil

        let link = appState.links(for: session.id).first { $0.linkType == .pr && $0.url == pr.url }
        let sent = link?.autoRebaseConflictHandoff?.prompts(forHead: pr.headRefOid) ?? 0
        switch Self.conflictHandoffDecision(promptsSentForHead: sent) {
        case .prompt(let number):
            // Record before dispatching, so a crash between the two can't
            // leave a prompt sent with no record of it.
            if let link {
                setConflictHandoff(
                    AutoRebaseConflictHandoff(headRefOid: pr.headRefOid, prompts: number),
                    sessionID: session.id, linkID: link.id)
            }
            // No chip: the conflict is already on screen three ways (the PR
            // pill's conflict glyph, the activity badge once the agent picks
            // it up, and the Rebase & Fix Conflicts button).
            publishAutoRebaseVerdict(nil, session: session, pr: pr)
            CrowLog.automation(
                "auto-rebase: #\(pr.number) conflicts — delegating to agent "
                + "(prompt \(number)/\(Self.maxConflictHandoffsPerHead) for this head, session \(session.id))")
            owner.onAutoRebaseConflicts?(session.id, pr.url, pr.number)
        case .escalate(let promptsSent):
            // `.blocked` fires `onAutoRebaseStuck` once per PR and reason.
            publishAutoRebaseVerdict(.conflictsUnresolved(prompts: promptsSent), session: session, pr: pr)
            CrowLog.automation(
                "auto-rebase: #\(pr.number) conflicts-unresolved — \(promptsSent) prompts already sent "
                + "for this head, escalating instead of prompting (session \(session.id))")
        }
    }

    /// A head whose base has been moving on without it for longer than
    /// `modernizeAfterDays` (crow#1811): don't update it, and ask the agent
    /// once to run `/crow-catch-up`. Internal (not private) so `@testable`
    /// tests can drive it without git, like
    /// ``handleRebaseConflicts(headKey:session:pr:)``.
    ///
    /// What happens next depends on what became of the prompt:
    /// - **sent**: the hand-off is recorded on the PR link and the head waits.
    ///   The per-head latch stays set, and the record keeps it that way
    ///   across a restart or a partial poll (see `applyAutoRebase`).
    /// - **held** for an agent that can't take it yet: recorded as not sent.
    ///   The head waits while the coordinator holds the prompt, and is handed
    ///   off again if the prompt is lost.
    /// - **not sent**, and nothing holds it: no record, so nothing waits on an
    ///   agent that was never asked. The attempt is deferred and retried with
    ///   backoff, and escalates to "Rebase stuck" like any other deferral.
    func handleModernizeDue(
        headKey: String, session: Session, pr: ViewerPR,
        baseBehindSince: Date, afterDays: Int, now: Date? = nil
    ) {
        let now = now ?? owner.mergeIO.now()
        autoRebaseFailureCounts[headKey] = nil
        // A head first latched "already on base" would otherwise be re-armed
        // by the 15-minute re-check, as CROW-1453 found for conflicts. A held
        // head likewise: the hand-off's own record keeps this one.
        autoRebaseUpToDateHeads[headKey] = nil
        autoRebaseHolds[headKey] = nil

        let link = appState.links(for: session.id).first { $0.linkType == .pr && $0.url == pr.url }
        // One hand-off per head. A path that re-armed the in-memory latch must
        // not send a second one.
        if let existing = link?.autoRebaseModernizeHandoff, existing.headRefOid == pr.headRefOid {
            autoRebaseDeferrals[headKey] = nil
            publishAutoRebaseVerdict(
                .waitingOnModernize(since: existing.baseBehindSince, asked: existing.promptSent),
                session: session, pr: pr)
            CrowLog.automation("auto-rebase: #\(pr.number) skipped:waiting-on-modernize (already handed off)")
            return
        }
        // Record before dispatching, as not sent yet: a crash between the two
        // then reads as a lost prompt and is handed off again, rather than as
        // an agent that was asked.
        if let link {
            setModernizeHandoff(
                AutoRebaseModernizeHandoff(
                    headRefOid: pr.headRefOid, baseBehindSince: baseBehindSince, handedOffAt: now,
                    promptSent: false),
                sessionID: session.id, linkID: link.id)
        }
        let days = Int(now.timeIntervalSince(baseBehindSince) / 86_400)
        CrowLog.automation(
            "auto-rebase: #\(pr.number) modernize-handoff — base \(pr.baseRefName) has moved on without "
            + "head \(pr.headRefOid.prefix(12)) for \(days) days (limit \(afterDays)); not updating it, "
            + "asking the agent to run /crow-catch-up (session \(session.id))")
        let request = AutoRebaseModernizeRequest(
            sessionID: session.id, prURL: pr.url, prNumber: pr.number,
            baseRefName: pr.baseRefName, baseBehindSince: baseBehindSince, afterDays: afterDays)
        let dispatch = owner.onAutoRebaseModernize?(request)
            ?? .notSent(why: "no prompt delivery is wired on this daemon")

        switch dispatch {
        case .sent:
            autoRebaseDeferrals[headKey] = nil
            if let link {
                setModernizeHandoff(
                    AutoRebaseModernizeHandoff(
                        headRefOid: pr.headRefOid, baseBehindSince: baseBehindSince, handedOffAt: now),
                    sessionID: session.id, linkID: link.id)
            }
            publishAutoRebaseVerdict(.waitingOnModernize(since: baseBehindSince, asked: true), session: session, pr: pr)
        case .held:
            autoRebaseDeferrals[headKey] = nil
            publishAutoRebaseVerdict(.waitingOnModernize(since: baseBehindSince, asked: false), session: session, pr: pr)
        case .notSent(let why):
            if let link { setModernizeHandoff(nil, sessionID: session.id, linkID: link.id) }
            CrowLog.automation("auto-rebase: #\(pr.number) modernize prompt reached no agent: \(why)")
            deferRebase(headKey: headKey, reason: .modernizePromptNotSent, session: session, pr: pr)
        }
    }

    /// The PR link's modernize hand-off, if any (crow#1811).
    private func modernizeHandoff(sessionID: UUID, prURL: String) -> AutoRebaseModernizeHandoff? {
        appState.links(for: sessionID).first { $0.linkType == .pr && $0.url == prURL }?.autoRebaseModernizeHandoff
    }

    /// A held modernize prompt reached the agent (crow#1811): record it as
    /// sent, so a restart doesn't send it again, and say so on the chip.
    func markModernizePromptDelivered(sessionID: UUID, prURL: String) {
        guard let link = appState.links(for: sessionID).first(where: { $0.linkType == .pr && $0.url == prURL }),
              var handoff = link.autoRebaseModernizeHandoff, !handoff.promptSent else { return }
        handoff.promptSent = true
        setModernizeHandoff(handoff, sessionID: sessionID, linkID: link.id)
        CrowLog.automation("auto-rebase: modernize prompt for \(prURL) reached the agent (session \(sessionID))")
        if appState.autoRebaseState[sessionID]?.reason == AutoRebaseVerdict.waitingOnModernizeReason,
           let session = appState.sessions.first(where: { $0.id == sessionID }) {
            publishAutoRebaseVerdict(
                .waitingOnModernize(since: handoff.baseBehindSince, asked: true), session: session, pr: nil)
        }
    }

    // MARK: - Durable conflict hand-off record (CROW-1453)

    /// Forget the conflict hand-off on `sessionID`'s PR link: the operator
    /// clicked **Rebase & Fix Conflicts**, so whatever the watcher counted is
    /// superseded by a person asking directly.
    func clearConflictHandoff(sessionID: UUID) {
        clearConflictHandoffs { $0.sessionID == sessionID }
    }

    /// Clear every recorded hand-off on a link matching `predicate`. Writes the
    /// store only when something was actually set, since the toggle-off path
    /// calls this on every poll.
    func clearConflictHandoffs(where predicate: (SessionLink) -> Bool) {
        clearLinkRecords(\.autoRebaseConflictHandoff, where: predicate)
    }

    /// Set or clear one link's hand-off record in `appState` and `store.json`.
    func setConflictHandoff(_ handoff: AutoRebaseConflictHandoff?, sessionID: UUID, linkID: UUID) {
        setLinkRecord(\.autoRebaseConflictHandoff, handoff, sessionID: sessionID, linkID: linkID)
    }

    // MARK: - Durable modernize hand-off record (crow#1811)

    /// Clear every modernize hand-off on a link matching `predicate`. Like
    /// ``clearConflictHandoffs(where:)``, writes the store only when one was set.
    func clearModernizeHandoffs(where predicate: (SessionLink) -> Bool) {
        clearLinkRecords(\.autoRebaseModernizeHandoff, where: predicate)
    }

    /// The branch is on its base again, so a modernize hand-off for it is
    /// finished: if it later goes longer than the limit without its base's
    /// commits, that is a new question for the agent (crow#1811).
    private func clearModernizeHandoff(session: Session, pr: ViewerPR) {
        clearModernizeHandoffs { $0.sessionID == session.id && $0.url == pr.url }
    }

    /// Set or clear one link's modernize hand-off in `appState` and `store.json`.
    func setModernizeHandoff(_ handoff: AutoRebaseModernizeHandoff?, sessionID: UUID, linkID: UUID) {
        setLinkRecord(\.autoRebaseModernizeHandoff, handoff, sessionID: sessionID, linkID: linkID)
    }

    // MARK: - Link records, shared by both hand-offs and the review prompt count

    private func clearLinkRecords<Record>(
        _ field: WritableKeyPath<SessionLink, Record?>, where predicate: (SessionLink) -> Bool
    ) {
        var cleared: Set<UUID> = []
        for (sessionID, links) in appState.links {
            var updated = links
            var changed = false
            for i in updated.indices
            where updated[i][keyPath: field] != nil && predicate(updated[i]) {
                updated[i][keyPath: field] = nil
                cleared.insert(updated[i].id)
                changed = true
            }
            if changed { appState.links[sessionID] = updated }
        }
        guard !cleared.isEmpty else { return }
        persistLinkRecords { data in
            for i in data.links.indices where cleared.contains(data.links[i].id) {
                data.links[i][keyPath: field] = nil
            }
        }
    }

    func setLinkRecord<Record: Equatable>(
        _ field: WritableKeyPath<SessionLink, Record?>, _ value: Record?, sessionID: UUID, linkID: UUID
    ) {
        guard var links = appState.links[sessionID],
              let i = links.firstIndex(where: { $0.id == linkID }) else { return }
        guard links[i][keyPath: field] != value else { return }
        links[i][keyPath: field] = value
        appState.links[sessionID] = links
        persistLinkRecords { data in
            for j in data.links.indices where data.links[j].id == linkID {
                data.links[j][keyPath: field] = value
            }
        }
    }

    /// Route through the shared, injected `store`, never a throwaway
    /// `JSONStore()`, whose full-store write could clobber another writer's
    /// record (#728).
    private func persistLinkRecords(_ body: (inout StoreData) -> Void) {
        owner.store.mutate(body)
    }

    /// A rebase attempt that provably had nothing to do. Never fires
    /// `onAutoRebasePushed` — announcing a rebase that didn't happen is exactly
    /// what `RebaseOutcome.alreadyUpToDate` exists to prevent (#944).
    ///
    /// The per-head `autoRebaseAttempted` key deliberately stays **set**: one
    /// check per head state is the whole point of the pre-check, and it is what
    /// bounds the widened candidate filter to one `git fetch` per head rather
    /// than one per poll. `autoRebaseUpToDateHeads` then lets `applyAutoRebase`
    /// re-arm it if GitHub's view of that same head later changes.
    private func recordRebaseNoOp(
        headKey: String, session: Session, pr: ViewerPR, source: String
    ) {
        autoRebaseFailureCounts[headKey] = nil
        autoRebaseDeferrals[headKey] = nil
        clearModernizeHandoff(session: session, pr: pr)
        autoRebaseHolds[headKey] = nil
        autoRebaseUpToDateHeads[headKey] = AutoRebaseUpToDateHead(
            mergeStateStatus: pr.mergeStateStatus,
            recheckAt: owner.mergeIO.now().addingTimeInterval(Self.autoRebaseUpToDateRecheckInterval))
        publishAutoRebaseVerdict(nil, session: session, pr: pr)
        // A CONFLICTING PR with a zero behind-count is definitionally stale
        // data — you cannot conflict with an ancestor. Say so, rather than
        // logging a bare no-op: this is the line someone greps when a PR shows
        // a conflict chip that no rebase will ever clear.
        let note = pr.mergeable == "CONFLICTING"
            ? " — github reports mergeable=CONFLICTING, which is stale"
            : ""
        CrowLog.automation(
            "auto-rebase: #\(pr.number) no-op:already-on-base (\(source), "
            + "github: \(pr.mergeStateStatus)/\(pr.mergeable))\(note)")
    }

    /// A head retrying can't help (#1590): its branch isn't on the remote that
    /// should hold it, or that remote refused our push for permissions. One
    /// `skipped:` line, no retry-budget hit, no chip and no `autoRebaseStuck`.
    /// The per-head key stays latched, so the head is looked at again only
    /// once it changes.
    private func recordRebaseSkip(
        headKey: String, session: Session, pr: ViewerPR, reason: String, detail: String
    ) {
        autoRebaseFailureCounts[headKey] = nil
        autoRebaseDeferrals[headKey] = nil
        publishAutoRebaseVerdict(nil, session: session, pr: pr)
        let oneLine = detail.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(300)
        CrowLog.automation("auto-rebase: #\(pr.number) skipped:\(reason) (\(oneLine))")
    }

    /// Record a deferred auto-rebase attempt: re-arm the per-head key so it can
    /// be dispatched again, but stamp a backoff deadline so a head that keeps
    /// deferring doesn't re-fetch every poll forever (#889). A *different*
    /// reason than last time restarts the backoff — the branch moved to a new
    /// situation, which deserves a prompt retry rather than the previous
    /// reason's accumulated delay.
    ///
    /// Past `autoRebaseStuckDeferralThreshold` the verdict escalates from
    /// `.stalled` to `.blocked` and fires `onAutoRebaseStuck`. That is a
    /// notification, **not** a give-up: the deferral keeps retrying at the
    /// backoff cap, so a human fix is picked up on the next cycle with nothing
    /// to re-arm. Before #944 this state simply backed off forever in silence.
    private func deferRebase(
        headKey: String, reason: AutoRebaseDeferReason, session: Session, pr: ViewerPR
    ) {
        autoRebaseFailureCounts[headKey] = nil
        autoRebaseAttempted.remove(headKey)
        let count = autoRebaseDeferrals[headKey].map { $0.reason == reason ? $0.count + 1 : 1 } ?? 1
        let delay = Self.autoRebaseDeferralBackoff(deferralCount: count)
        autoRebaseDeferrals[headKey] = AutoRebaseDeferral(
            reason: reason, count: count, retryAt: owner.mergeIO.now().addingTimeInterval(delay))
        publishAutoRebaseVerdict(.deferred(reason, count: count), session: session, pr: pr)
        CrowLog.automation(
            "auto-rebase: #\(pr.number) deferred:\(reason.rawValue) "
            + "(deferral \(count), retry in \(Int(delay))s"
            + "\(Self.shouldEscalateDeferral(deferralCount: count) ? ", escalated" : "")")
    }

    /// Publish what the auto-rebase watcher concluded about this session's
    /// branch, and notify the first time a permanent verdict appears. `nil`
    /// clears. The auto-rebase twin of `publishAutoMergeVerdict`, and it
    /// co-locates publish / clear / notify-once for the same reason: no call
    /// site can then do three of the four.
    ///
    /// Unlike auto-merge, silence really is the default — nothing opts a PR
    /// into auto-rebase, so a published state only ever means "Crow tried and
    /// couldn't".
    private func publishAutoRebaseVerdict(
        _ verdict: AutoRebaseVerdict?, session: Session, pr: ViewerPR?
    ) {
        guard let verdict else {
            appState.autoRebaseState.removeValue(forKey: session.id)
            clearAutoRebaseStuckNotifications(prURL: pr?.url)
            return
        }
        let state = verdict.state
        appState.autoRebaseState[session.id] = state
        guard state.phase == .blocked, let pr else {
            if state.phase != .blocked { clearAutoRebaseStuckNotifications(prURL: pr?.url) }
            return
        }
        // Keyed with the reason, like `autoMergeBlockNotified`: a branch that
        // moves from `ahead` to `diverged` is a genuinely new situation for a
        // human to look at, and deserves to be announced again.
        let key = "\(pr.url)\n\(state.reason)"
        guard autoRebaseStuckNotified.insert(key).inserted else { return }
        owner.onAutoRebaseStuck?(session.id, pr.url, pr.number, state)
    }

    /// Drop the notify-once latch for every reason on `prURL`, so a branch that
    /// un-wedges and later re-wedges announces itself again.
    private func clearAutoRebaseStuckNotifications(prURL: String?) {
        guard let prURL else { return }
        autoRebaseStuckNotified = autoRebaseStuckNotified.filter { !$0.hasPrefix("\(prURL)\n") }
    }
}

/// What auto-rebase hands the daemon when a PR head is old enough for
/// `/crow-catch-up` (crow#1811): enough for
/// ``AutoRespondCoordinator/dispatchModernize(_:)`` to write the prompt
/// without looking anything up again.
public struct AutoRebaseModernizeRequest: Sendable, Equatable {
    public let sessionID: UUID
    public let prURL: String
    public let prNumber: Int
    /// The branch the PR targets, e.g. `main`.
    public let baseRefName: String
    /// When the oldest base commit the head lacks landed.
    public let baseBehindSince: Date
    /// `AutoRespondSettings.modernizeAfterDays` when the hand-off was made.
    public let afterDays: Int

    public init(
        sessionID: UUID, prURL: String, prNumber: Int, baseRefName: String,
        baseBehindSince: Date, afterDays: Int
    ) {
        self.sessionID = sessionID
        self.prURL = prURL
        self.prNumber = prNumber
        self.baseRefName = baseRefName
        self.baseBehindSince = baseBehindSince
        self.afterDays = afterDays
    }
}

/// What became of a modernize prompt (crow#1811), as the daemon reports it
/// back to auto-rebase. It decides whether auto-rebase may wait on the agent.
public enum AutoRebaseModernizeDispatch: Sendable, Equatable {
    /// The prompt reached the agent.
    case sent
    /// The prompt is queued in memory until the agent can take it: it exited,
    /// is at its usage limit, or an SDK runner isn't attached. `why` is for the
    /// log.
    case held(why: String)
    /// Nothing reached the agent and nothing is queued: no agent terminal, or
    /// it isn't ready. Auto-rebase retries with backoff instead of waiting.
    case notSent(why: String)
}

// MARK: - IssueTracker compatibility surface (CROW-1094)
//
// Preserves the `IssueTracker.<symbol>` / `tracker.<member>` spelling used by
// the tests and by AutoReReviewController (shouldAttemptAutoRebase). All logic
// and state live on `AutoRebaseController`.
extension IssueTracker {
    typealias AutoRebaseVerdict = AutoRebaseController.AutoRebaseVerdict
    typealias AutoRebaseDeferReason = AutoRebaseController.AutoRebaseDeferReason
    typealias AutoRebaseUpToDateHead = AutoRebaseController.AutoRebaseUpToDateHead

    nonisolated static func shouldAttemptAutoRebase(pr: ViewerPR) -> Bool {
        AutoRebaseController.shouldAttemptAutoRebase(pr: pr)
    }
    nonisolated static func sessionEligibleForAutoRebase(_ session: Session) -> Bool {
        AutoRebaseController.sessionEligibleForAutoRebase(session)
    }
    nonisolated static func shouldRetryFailedRebase(failureCount: Int) -> Bool {
        AutoRebaseController.shouldRetryFailedRebase(failureCount: failureCount)
    }
    nonisolated static func shouldEscalateDeferral(deferralCount: Int) -> Bool {
        AutoRebaseController.shouldEscalateDeferral(deferralCount: deferralCount)
    }
    nonisolated static func autoRebaseDeferralBackoff(deferralCount: Int) -> TimeInterval {
        AutoRebaseController.autoRebaseDeferralBackoff(deferralCount: deferralCount)
    }
    nonisolated static func shouldRecheckUpToDateHead(
        _ seen: AutoRebaseUpToDateHead, currentStatus: String, now: Date
    ) -> Bool {
        AutoRebaseController.shouldRecheckUpToDateHead(seen, currentStatus: currentStatus, now: now)
    }

    nonisolated static var maxAutoRebaseFailureRetries: Int { AutoRebaseController.maxAutoRebaseFailureRetries }
    nonisolated static var autoRebaseDeferralBaseDelay: TimeInterval { AutoRebaseController.autoRebaseDeferralBaseDelay }
    nonisolated static var autoRebaseDeferralMaxDelay: TimeInterval { AutoRebaseController.autoRebaseDeferralMaxDelay }
    nonisolated static var autoRebaseStuckDeferralThreshold: Int { AutoRebaseController.autoRebaseStuckDeferralThreshold }
    nonisolated static var autoRebaseUpToDateRecheckInterval: TimeInterval { AutoRebaseController.autoRebaseUpToDateRecheckInterval }

    var autoRebaseInFlight: Set<String> {
        get { autoRebase.autoRebaseInFlight } set { autoRebase.autoRebaseInFlight = newValue }
    }
    var autoRebaseAttempted: Set<String> {
        get { autoRebase.autoRebaseAttempted } set { autoRebase.autoRebaseAttempted = newValue }
    }
    var autoRebaseUpToDateHeads: [String: AutoRebaseUpToDateHead] {
        get { autoRebase.autoRebaseUpToDateHeads } set { autoRebase.autoRebaseUpToDateHeads = newValue }
    }
    var autoRebaseDeferrals: [String: AutoRebaseController.AutoRebaseDeferral] {
        get { autoRebase.autoRebaseDeferrals } set { autoRebase.autoRebaseDeferrals = newValue }
    }
    var autoRebaseFailureCounts: [String: Int] {
        get { autoRebase.autoRebaseFailureCounts } set { autoRebase.autoRebaseFailureCounts = newValue }
    }

    /// The operator asked the agent to fix conflicts by hand (the **Rebase &
    /// Fix Conflicts** quick action), so forget what auto-rebase counted for
    /// this session's PR (CROW-1453). The daemon's `quick-action` handler calls
    /// this; it is not part of the auto hand-off, which also dispatches
    /// `.fixConflicts`.
    public func clearAutoRebaseConflictHandoff(sessionID: UUID) {
        autoRebase.clearConflictHandoff(sessionID: sessionID)
    }

    /// A held modernize prompt for `prURL` reached `sessionID`'s agent
    /// (crow#1811): record it as sent, so a restart doesn't send it again.
    public func markModernizePromptDelivered(sessionID: UUID, prURL: String) {
        autoRebase.markModernizePromptDelivered(sessionID: sessionID, prURL: prURL)
    }
}
