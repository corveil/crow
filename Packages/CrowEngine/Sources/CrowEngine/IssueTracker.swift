import Foundation
import CrowCore
import CrowPersistence
import CrowProvider

/// Polls GitHub/GitLab for issues assigned to the current user.
///
/// GitHub polling routes through `CrowProvider`'s `TaskBackend.listAssigned`
/// and `CodeBackend.listMonitoredPRs` (see ADR 0005). The PR side picks up
/// review requests, viewer PRs, and rate-limit observation in one batched
/// GraphQL call; the task side fetches open + recently-closed issues in
/// another. Per-session PR detection, PR status, and auto-complete all
/// piggyback on those two responses — no per-session `gh` calls. The
/// `rateLimit` block on each response feeds `AppState.githubRateLimit`,
/// and a soft threshold + 403 detection suspend polling when quotas are low.
///
/// `refresh()` snapshots `AppState`/config on MainActor, runs provider I/O
/// off the actor (`BoardPoller.fetchOffActor`), and applies results in one
/// hop so a 5–10s GraphQL poll cannot starve CLI RPCs (CROW-1179). PR-status
/// piggyback (needs-refine, sticky `crow:merge`) lives on `PRStatusController`
/// (CROW-1251); `applyFetchedBoard` still drives it after session-PR links
/// and before attribution / auto-complete.
@MainActor
public final class IssueTracker {
    let appState: AppState
    let providerManager: ProviderManager
    /// Shared store instance (injected by AppDelegate). PR attributions MUST
    /// be written through the same `JSONStore` that `SessionService` mutates
    /// — an ad-hoc `JSONStore()` write would be clobbered by the next
    /// mutation of the shared instance's older in-memory snapshot. Every
    /// attribution write is followed by `syncPRAttributionMirror()` so the
    /// read-only `appState.prAttributions` mirror (the scorecard's
    /// merged and rework counts) stays current.
    let store: JSONStore
    private var timer: Timer?
    private let pollInterval: TimeInterval = 60 // 1 minute
    private var isRefreshing = false

    /// Local alias for the canonical `PRRecord` shape now living in
    /// `CrowProvider`. The migration kept the name in place to minimize the
    /// IssueTracker diff — every `ViewerPR` in this file is a `PRRecord`.
    typealias ViewerPR = PRRecord

    /// Callback for new review request notifications (set by AppDelegate).
    public var onNewReviewRequests: (([ReviewRequest]) -> Void)?

    /// Fires when a newly assigned issue carries the auto-create label
    /// (`crow:auto`) or the explore label (`crow:explore`) and has no existing
    /// session. Wired to dispatch the work-on-issue / explore-issue flow and
    /// post a notification. The kind says which seed prompt to dispatch;
    /// `crow:auto` wins when both labels are present (CROW-1149).
    public var onAutoCreateRequest: ((AssignedIssue, AutoCreateKind) -> Void)?

    /// Callback fired on every successful review-request refresh with the full
    /// post-cross-reference snapshot (including the first fetch). Used by the
    /// auto-review opt-in path so requests already pending at app launch
    /// trigger a session, not just newly-arrived ones.
    public var onReviewRequestsRefreshed: (([ReviewRequest]) -> Void)?

    /// Callback fired on every successful PR refresh with the viewer's own
    /// PRs that need a self-review started (CROW-1767): open, non-draft PRs of
    /// live work sessions, in a repo a workspace lists in
    /// ``WorkspaceInfo/selfReviewRepos``, with no `crow/review` verdict on the
    /// head yet. Fires with an empty list too, like
    /// `onReviewRequestsRefreshed`. crowd hands the candidates to the same
    /// kickoff queue as requested reviews. See ``SelfReviewKickoff``.
    public var onSelfReviewCandidates: (([SelfReviewKickoff.Candidate]) -> Void)?

    /// Callback fired with second-PR offers to spawn a child for without
    /// asking (crow#1833): only while the `threads.children` trial and
    /// `threads.children.autoAdopt` are both on, and each offer once per run
    /// of crowd unless handed back through ``retryAutoAdopt(_:)``. crowd runs
    /// `spawn-child --pr` for each, one at a time. See ``SecondPROffers``.
    public var onAutoAdoptSecondPRs: (([SessionPROffer]) -> Void)?

    /// Hand `offer` to ``onAutoAdoptSecondPRs`` again on a later poll
    /// (crow#1833): auto-adopt didn't spawn for it, so it hasn't used its
    /// one try.
    public func retryAutoAdopt(_ offer: SessionPROffer) {
        reconciler.retryAutoAdopt(offer)
    }

    /// Callback fired immediately after `appState.isLoadingIssues` flips, in
    /// both directions. Lets a client-facing UI be nudged at the moment the
    /// flag is observable, rather than guessing around `refresh()` from the
    /// outside: a nudge issued *before* `refresh()` races the flag being set,
    /// and fires spuriously when the rate-limit guard skips the poll
    /// (CROW-771). Fires only on a real transition, so a skipped poll is
    /// silent.
    public var onLoadingIssuesChanged: (() -> Void)?

    /// Callback for detected PR status transitions — fires once per
    /// transition, after dedupe. Wired in AppDelegate to drive notifications
    /// and the auto-respond coordinator.
    public var onPRStatusTransitions: (([PRStatusTransition]) -> Void)?

    /// Whether auto-respond still holds a "changes requested" prompt for
    /// `(sessionID, prURL)`, or has one in flight. That prompt hasn't had its
    /// chance yet, so it is neither repeated nor given up on (crow#1919).
    /// Defaults to `false`.
    public var changesRequestedPromptQueuedProvider: (UUID, String) -> Bool = { _, _ in false }

    /// Crow stopped prompting about a "changes requested" review: the session,
    /// the PR's number and the sentence to show. Fires once per review
    /// submission, restarts included (crow#1919).
    public var onReviewPromptsStopped: ((UUID, Int, ReviewPromptStop) -> Void)?

    /// An agent was given a "changes requested" prompt, sent or held: count
    /// it against its review (crow#1919). A prompt that reached no agent isn't
    /// reported here, so it doesn't use up the retry.
    public func noteChangesRequestedPrompt(_ transition: PRStatusTransition, now: Date = Date()) {
        prStatus.noteChangesRequestedPrompt(transition, now: now)
    }

    /// A counted "changes requested" prompt was dropped without reaching the
    /// agent: take it off its review's count, so it doesn't use up the retry
    /// (crow#1919).
    public func noteChangesRequestedPromptLost(_ transition: PRStatusTransition) {
        prStatus.noteChangesRequestedPromptLost(transition)
    }
    /// A session's PR merged (`true`) or closed without merging, as the board
    /// poll completes the session for it: the session, how it ended, and the
    /// PR's number when the poll read it. crowd sends a child's parent a
    /// child notice from it (crow#1831).
    public var onSessionPRFinished: ((UUID, Bool, Int?) -> Void)?

    /// Callback fired to delete a session during auto-cleanup.
    /// Wired in AppDelegate to call `appState.onDeleteSession`.
    public var onDeleteSession: ((UUID) async -> Void)?
    /// Fail the open reviews whose clone was deleted (crow#1921), each poll.
    public var onCheckReviewClones: (() -> Void)?

    /// Fired after every write to the PR attributions, once
    /// `appState.prAttributions` holds it. crowd snapshots the attention
    /// record of each session a newly merged PR names (crow#1812).
    public var onPRAttributionsChanged: (@MainActor () -> Void)?

    /// Reads the latest `AppConfig.autoMergeWatcherEnabled` snapshot on
    /// every poll. Closure rather than direct AppConfig binding so toggling
    /// the setting in Settings takes effect on the next refresh without
    /// re-initializing the tracker. Defaults to a closure that returns
    /// `false` so the watcher is inert until AppDelegate wires it (CROW-299).
    public var autoMergeWatcherEnabledProvider: () -> Bool = { false }

    /// Reads the latest `AppConfig.autoCreateWatcherEnabled` snapshot on
    /// every poll. Closure-based so toggling the setting in Settings takes
    /// effect on the next refresh without re-initializing the tracker.
    /// Defaults to `false` so the `crow:auto`-label automation is inert
    /// until AppDelegate wires it (CROW-312).
    public var autoCreateWatcherEnabledProvider: () -> Bool = { false }

    /// Reads the latest config for the auto-merge watcher's per-repo
    /// merge-without-review opt-in (CROW-1763,
    /// ``WorkspaceInfo/mergeWithoutReviewRepos``) and self-review opt-in
    /// (CROW-1767, ``WorkspaceInfo/selfReviewRepos``, which adds the
    /// `crow/review` gate). Consulted only for a PR whose repo forbids GitHub
    /// auto-merge, so the disk read is rare. Defaults to `nil`, which means
    /// "no repo opted in": the direct-merge fallback keeps requiring an
    /// approval until crowd wires this.
    public var mergeWithoutReviewConfigProvider: () -> AppConfig? = { nil }

    /// Fires after Crow has successfully enabled GitHub native auto-merge
    /// on a PR. Wired in AppDelegate to post the user-facing notification.
    /// (The durable audit-log line is `NSLog`'d at the call site so it
    /// lands in Console regardless of notification settings.)
    public var onAutoMergeEnabled: ((UUID, String, Int) -> Void)?

    /// Fires the first time Crow concludes it will NOT merge a `crow:merge` PR
    /// for a reason a human has to fix. The counterpart to `onAutoMergeEnabled`
    /// — and the more important of the two, because a permanent skip latches:
    /// there is no later poll that will notice it again, so this callback and
    /// the automation log are the only channels that ever mention it (#888).
    /// Fires at most once per (PR, reason); see `autoMergeBlockNotified`.
    public var onAutoMergeBlocked: ((UUID, String, Int, AutoMergeState) -> Void)?

    /// Reads the latest `AutoRespondSettings.autoRebaseAndResolveConflicts`
    /// snapshot on every poll. Closure (not a stored value) so toggling the
    /// setting takes effect on the next refresh. Defaults to a closure
    /// returning `false` so the watcher is inert until AppDelegate wires it
    /// (CROW-318, moved into AutoRespondSettings by CROW-551).
    public var autoRebaseAndResolveConflictsProvider: () -> Bool = { false }

    /// How auto-rebase brings this session's PR up to date (CROW-1544): the
    /// session's workspace override, else the global
    /// `AutoRespondSettings.prUpdateStrategy`. Read on every attempt so a
    /// Settings edit applies to the next one. Defaults to `.rebase`, the
    /// behaviour before the setting existed.
    public var prUpdateStrategyProvider: (Session) -> PRUpdateStrategy = { _ in .rebase }

    /// Reads `AutoRespondSettings.modernizeAfterDays` on every poll
    /// (crow#1811): how long a PR may go without its base's newer commits
    /// before auto-rebase hands it to `/crow-modernize` instead of updating
    /// it. Defaults to `0`, the check off, so auto-rebase behaves as it did
    /// before the setting until crowd wires the configured value.
    public var modernizeAfterDaysProvider: () -> Int = { 0 }

    /// Reads the latest `AutoRespondSettings.respondToChangesRequested`
    /// snapshot on every poll. Gates the stateless "needs refine" emission
    /// (CROW-508) — when the user has opted out, we suppress both the
    /// notification and the dispatch, so they don't see fresh "Changes
    /// Requested" banners every cooldown window. Defaults to a closure
    /// returning `false` so the path stays inert until AppDelegate wires it.
    public var respondToChangesRequestedProvider: () -> Bool = { false }

    /// Reads the latest `AutoRespondSettings.autoReRequestReview` snapshot on
    /// every poll. Gates the auto-re-request watcher (CROW-921). Defaults to a
    /// closure returning `false` so the watcher is inert until CrowDaemon
    /// wires it — the failure mode that left CROW-782 dark for weeks, and the
    /// reason `wireTrackerAutomations` runs unconditionally.
    public var autoReRequestReviewProvider: () -> Bool = { false }

    /// Fires after Crow updated a PR branch from its base and pushed it. The
    /// last value is what was done, which isn't always the configured strategy:
    /// `.rebase` is rebased and force-pushed, `.merge` is merged and pushed
    /// without force (CROW-1544). A branch the base was already merged into is
    /// merged in either mode. Wired by the daemon to post a notification.
    public var onAutoRebasePushed: ((UUID, String, Int, PRUpdateStrategy) -> Void)?

    /// Fires when an auto-rebase hit conflicts that need a human/Claude.
    /// Wired in AppDelegate to delegate resolution to the session's Claude
    /// terminal (the `fixConflicts` quick action) and notify.
    public var onAutoRebaseConflicts: ((UUID, String, Int) -> Void)?

    /// Fires once per PR head when auto-rebase finds a PR whose base has been
    /// moving on without it for longer than `modernizeAfterDays` (crow#1811).
    /// Auto-rebase doesn't update that head. The daemon asks the session's
    /// agent to run `/crow-modernize` (``AutoRespondCoordinator/dispatchModernize(_:)``)
    /// and returns what became of the prompt: auto-rebase waits on a prompt
    /// that was sent or is held, and retries one that went nowhere. Unwired, a
    /// hand-off counts as not sent.
    public var onAutoRebaseModernize: ((AutoRebaseModernizeRequest) -> AutoRebaseModernizeDispatch)?

    /// Whether a held modernize prompt for `(sessionID, prURL)` is still queued
    /// for the agent (crow#1811). A held hand-off whose prompt is no longer
    /// queued, and never reached the agent, was lost (a restart drops held
    /// prompts), so auto-rebase hands the head off again. Defaults to `false`.
    public var modernizePromptQueuedProvider: (UUID, String) -> Bool = { _, _ in false }

    /// Gives a session's agent its merge mode's contract, the mode's seed
    /// (crow#1817), and says what became of it: crowd wires it to
    /// ``AutoRespondCoordinator/dispatchAutonomySeed(sessionID:mode:)``.
    /// Unwired, no seed goes out. See ``deliverAutonomySeeds()``.
    public var onAutonomySeed: ((UUID, SessionAutonomy) -> QuickActionDispatchResult)?

    /// Fires when an auto-rebase has deferred often enough that only a human
    /// can unwedge it (#944) — a dirty worktree, or a branch holding commits
    /// `origin` doesn't — or when one PR head has already had
    /// `maxConflictHandoffsPerHead` conflict prompts and still conflicts
    /// (`conflicts-unresolved`, CROW-1453). The twin of `onAutoMergeBlocked`,
    /// and it takes the state for the same reason: the daemon renders
    /// `state.message` verbatim rather than re-deriving a sentence from the
    /// reason token.
    ///
    /// Unlike `onAutoRebaseConflicts` this must **not** hand off to the agent.
    /// For a wedged branch there are no conflicts to resolve, and a diverged
    /// branch by definition holds work a `git reset --hard` would destroy; for
    /// `conflicts-unresolved` the agent has already been asked and couldn't.
    public var onAutoRebaseStuck: ((UUID, String, Int, AutoRebaseState) -> Void)?

    /// The PR host, git, the clock and the attempt tasks, as the auto-merge,
    /// auto-rebase and re-request watchers use them. Tests replace it before the first
    /// poll (crow#1974).
    lazy var mergeIO = MergeControllerIO.live(providerManager: providerManager)

    /// Previously seen review request IDs for delta detection.
    private var previousReviewRequestIDs: Set<String> = []
    private var isFirstFetch = true
    /// This launch has seen that none of the viewer's `crow:reviewing` labels
    /// are left (crow#1975), so it stops looking for them.
    private var oldReviewingLabelsGone = false

    /// Label that triggers the auto-create flow when present on an open
    /// assigned issue. Removed after a successful dispatch (best-effort) so
    /// the trigger is one-shot and visible across machines.
    /// `nonisolated` so BoardPoller's pure helpers (and their tests) can
    /// read it without hopping to the main actor.
    nonisolated static let autoCreateLabel = "crow:auto"

    /// Label that triggers an exploration session instead of a build
    /// (CROW-1149). Same pickup / strip semantics as `autoCreateLabel`. When
    /// both labels are present, `crow:auto` wins (implementation is the
    /// stronger intent) and both are stripped.
    nonisolated static let exploreCreateLabel = "crow:explore"

    /// Which seed prompt the auto-create watcher should dispatch. Nested on
    /// the tracker so BoardPoller / the daemon share one vocabulary.
    public enum AutoCreateKind: String, Sendable, Equatable {
        case work
        case explore
    }

    /// Guards the GitHub-scope console warning so it fires once per session.
    private var didLogGitHubScopeWarning = false

    /// Guards the GitHub-SAML console warning so it fires once per session.
    private var didLogGitHubSAMLWarning = false

    /// When non-nil and in the future, all polls are skipped.
    private var suspendedUntil: Date?

    /// Below this many remaining GraphQL points we proactively skip a cycle.
    private let rateLimitThreshold = 50

    // MARK: - Collaborators (CROW-1094 / CROW-1251)

    /// PR→session attribution + the #694 rework/revert signals. Extracted from
    /// this file per CROW-1094; `lazy` so it can take an `unowned` back-ref to
    /// this fully-initialized tracker. `refresh()` still drives it in order.
    lazy var attribution = PRAttributionRecorder(owner: self)

    /// Auto-complete + auto-cleanup, and the public review-kickoff decision.
    /// Extracted per CROW-1094; `refresh()` still drives it in order.
    lazy var completion = SessionCompletionController(owner: self)

    /// Session ↔ PR link detection + reconciliation, and the public
    /// session-capability predicates. Extracted per CROW-1094.
    lazy var reconciler = PRLinkReconciler(owner: self)

    /// GitHub/GitLab/Jira board poll, stale-PR follow-up, PR dedup, and the
    /// `crow:auto` dispatch. Extracted per CROW-1094; `refresh()` drives it.
    lazy var boardPoller = BoardPoller(owner: self)

    /// Auto re-request-review watcher (CROW-921). Extracted per CROW-1094;
    /// `applyPRStatuses` drives it each poll.
    lazy var autoReReview = AutoReReviewController(owner: self)

    /// Auto-rebase watcher (CROW-318). Extracted per CROW-1094; `applyPRStatuses`
    /// drives it each poll.
    lazy var autoRebase = AutoRebaseController(owner: self)

    /// Auto-merge watcher (CROW-299) and the shared codeBackend /
    /// prHasCrowAuthoredCommit helpers. Extracted per CROW-1094.
    lazy var autoMerge = AutoMergeController(owner: self)

    /// PR-status piggyback (needs-refine, sticky `crow:merge`, first-observation
    /// skip). Extracted per CROW-1251; `refresh()` / `applyFetchedBoard` still
    /// drive it in the current order. Auto-merge / auto-rebase / auto-re-review
    /// still run from this pass.
    lazy var prStatus = PRStatusController(owner: self)

    public init(appState: AppState, providerManager: ProviderManager, store: JSONStore) {
        self.appState = appState
        self.providerManager = providerManager
        self.store = store
    }

    public func start() {
        // Initial fetch. Post-CROW-508 the tracker is stateless across
        // restarts — the "needs refine" rule derives from PR data on every
        // poll, so there's no `hydratePersistedState` to call here.
        Task { await refresh() }

        // Poll on interval
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refresh()
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Warnings

    /// Surface a missing-scope warning: console once per session, UI banner every time.
    func reportScopeWarning(_ scope: String) {
        let msg = "GitHub token missing '\(scope)' scope — run 'gh auth refresh -s \(scope)'"
        if !didLogGitHubScopeWarning {
            print("[IssueTracker] \(msg)")
            didLogGitHubScopeWarning = true
        }
        appState.githubScopeWarning = msg
    }

    /// Drop the warning after a successful poll. Re-arms the once-per-session log
    /// so a future regression will print again.
    func clearScopeWarning() {
        if appState.githubScopeWarning != nil {
            appState.githubScopeWarning = nil
        }
        didLogGitHubScopeWarning = false
    }

    /// Surface a SAML-enforcement warning: console once per session, UI banner
    /// every time. Fires when an org's SAML SSO blocks the OAuth token — the
    /// backend recovers accessible-org tickets and flags the response, so this
    /// is informational, not fatal.
    func reportSAMLWarning() {
        let msg = "GitHub: an org enforces SAML SSO and your token isn't authorized — its tickets are hidden. "
            + "Authorize it at github.com/settings/connections, or ignore if you don't use it on this machine."
        if !didLogGitHubSAMLWarning {
            print("[IssueTracker] \(msg)")
            didLogGitHubSAMLWarning = true
        }
        appState.githubSAMLWarning = msg
    }

    /// Drop the SAML warning after a poll with no SAML restriction. Re-arms the
    /// once-per-session log so a future regression will print again.
    func clearSAMLWarning() {
        if appState.githubSAMLWarning != nil {
            appState.githubSAMLWarning = nil
        }
        didLogGitHubSAMLWarning = false
    }

    private func reportRateLimitWarning(resetAt: Date) {
        let fmt = DateFormatter()
        fmt.dateStyle = .none
        fmt.timeStyle = .short
        appState.rateLimitWarning = "GitHub rate-limited, retrying at \(fmt.string(from: resetAt))"
    }

    private func clearRateLimitWarning() {
        if appState.rateLimitWarning != nil {
            appState.rateLimitWarning = nil
        }
        suspendedUntil = nil
    }

    // MARK: - Rate-Limit Guard

    /// Returns false if polling is suspended (recent 403) or the observed
    /// `rateLimit.remaining` is below the threshold with a future reset.
    private func shouldPoll() -> Bool {
        let now = Date()
        if let suspendedUntil, suspendedUntil > now {
            return false
        }
        if let rl = appState.githubRateLimit,
           rl.remaining < rateLimitThreshold,
           rl.resetAt > now {
            if appState.rateLimitWarning == nil {
                reportRateLimitWarning(resetAt: rl.resetAt)
            }
            return false
        }
        return true
    }

    /// If `stderr` indicates a rate-limit error, suspend polling until `resetAt`
    /// (or ~5 min if no reset could be parsed) and return true.
    @discardableResult
    private func handleGraphQLRateLimit(stderr: String) -> Bool {
        let s = stderr.lowercased()
        let isRateLimit = s.contains("rate limit")
            || s.contains("was submitted too quickly")
            || s.contains("abuse")
        guard isRateLimit else { return false }

        let resetAt = parseResetAt(from: stderr) ?? Date().addingTimeInterval(5 * 60)
        suspendedUntil = resetAt
        reportRateLimitWarning(resetAt: resetAt)
        print("[IssueTracker] GitHub rate-limited — suspending polling until \(resetAt)")
        return true
    }

    /// Best-effort parse of `X-RateLimit-Reset` (epoch seconds) or `Retry-After`
    /// (seconds) from `gh` stderr. gh usually surfaces neither in stderr, so this
    /// often returns nil and we fall back to a default window.
    private func parseResetAt(from stderr: String) -> Date? {
        // Look for "X-RateLimit-Reset: 1723456789" style lines.
        if let match = stderr.range(of: #"X-RateLimit-Reset:\s*(\d+)"#, options: .regularExpression) {
            let num = stderr[match]
                .split(separator: ":").last?
                .trimmingCharacters(in: .whitespaces)
            if let num, let epoch = TimeInterval(num) {
                return Date(timeIntervalSince1970: epoch)
            }
        }
        if let match = stderr.range(of: #"Retry-After:\s*(\d+)"#, options: .regularExpression) {
            let num = stderr[match]
                .split(separator: ":").last?
                .trimmingCharacters(in: .whitespaces)
            if let num, let secs = TimeInterval(num) {
                return Date().addingTimeInterval(secs)
            }
        }
        return nil
    }

    // MARK: - Refresh

    public func refresh() async {
        guard !isRefreshing else { return }

        // CROW-1219: local git + store only — does not create a checkout, and
        // does not need GitHub. Runs even when the poll is rate-limited so
        // `primaryWorktree(for:)` / merge labels recover without waiting on
        // `gh`. The `git` inference runs off MainActor (CROW-1346); the
        // re-check-then-append back on MainActor is what keeps an
        // overlapping refresh from double-appending.
        if let devRoot = ConfigStore.loadDevRoot() {
            _ = await MissingWorktreeRecovery.recoverAll(
                appState: appState, store: store, devRoot: devRoot)
        }
        // Local too (crow#1817): each session's agent hears its merge mode's
        // contract, with or without GitHub.
        deliverAutonomySeeds()
        // Recovery can suspend, so another refresh may have taken the poll
        // lock meanwhile. Re-check before taking it, or two polls could
        // fetch + apply concurrently and the first `defer` would clear the
        // flag under the second (the CROW-1179 tear).
        guard !isRefreshing else { return }

        guard shouldPoll() else {
            if let suspendedUntil {
                print("[IssueTracker] skipping refresh — rate-limited until \(suspendedUntil)")
            }
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        // Announce the in-flight window only once the flag is actually set, so
        // an observer that re-reads on the nudge can never miss it (CROW-771).
        appState.isLoadingIssues = true
        onLoadingIssuesChanged?()
        defer {
            appState.isLoadingIssues = false
            onLoadingIssuesChanged?()
        }

        let startedAt = Date()

        guard let devRoot = ConfigStore.loadDevRoot(),
              let config = ConfigStore.loadConfig(devRoot: devRoot) else { return }

        // Snapshot on the state actor (milliseconds). Provider I/O — including
        // Jira `op read` — runs off MainActor so CLI RPCs can hop on while a
        // 5–10s GraphQL poll is in flight (CROW-1179). `isRefreshing` stays
        // true across the hop so a second poll cannot tear `appState`.
        let snapshot = boardPoller.captureSnapshot(config: config)
        let providerManager = self.providerManager
        let fetch = await Task.detached(priority: .utility) {
            await BoardPoller.fetchOffActor(snapshot: snapshot, providerManager: providerManager)
        }.value

        await applyPolledBoard(fetch, polled: config) { ConfigStore.loadConfig(devRoot: devRoot) }

        // Rework signals (#694, crow#1981): stamp reverts and named
        // regression fixes from the default branches' commit messages. Runs
        // after the apply hop so attributions are already written; the
        // fetches themselves hop off MainActor. Skipped when the PR query
        // failed: attributions weren't updated, so there is nothing new.
        if fetch.ghResult?.prDataAvailable == true {
            await attribution.scanDefaultBranchesForRework()
        }

        // Canonicalize `.pr` links registered on a stale GitHub owner alias so
        // the exact-URL status join (and the stale-PR `PRRef`) can correlate
        // them (CROW-1268). Gated on the payload it just applied, so healthy
        // canonical links cost nothing; the per-repo redirect cache bounds
        // lookups to at most once per repo. Runs before the missing-link
        // reconcile (they touch disjoint sets: canonicalize fixes links that
        // exist but are aliased; reconcile attaches links that are missing).
        if let ghResult = fetch.ghResult, ghResult.prDataAvailable {
            let knownPRURLs = Set((ghResult.viewerPRs + fetch.staleFetch.prs).map { $0.url })
            await reconciler.canonicalizeAliasedPRLinks(knownPRURLs: knownPRURLs)
        }

        // Reconcile any session still missing a .pr link by querying the
        // provider directly on (repoSlug, headBranch). Covers PRs that aren't
        // in the viewer's open-PR payload (other author, merged/closed, etc).
        // Runs after the reactive path so we only ask providers for the
        // sessions that actually need it. Safe for GitLab-only or no-GitHub
        // workspaces — the GitHub branch is gated by candidate count.
        await reconciler.reconcileMissingPRLinks()

        // Reviews whose clone was deleted under them (crow#1921). After
        // auto-complete, so a round whose verdict just landed completes on it.
        onCheckReviewClones?()

        // Auto-cleanup expired completed/archived sessions. Runs outside
        // the ghResult block so it fires even without GitHub data. Placed
        // after auto-complete so freshly completed sessions respect the
        // full retention window.
        await completion.autoCleanupExpiredSessions(config: config)

        // `crow/reviewing` statuses the poll shows are wrong: a live review
        // whose PR got a new head, or the viewer's own with no live review
        // session (crash, abandoned round, restart). Runs after cleanup so a
        // session this poll just deleted is already gone from the live set.
        if config.reviewInProgressLabelEnabled {
            let backend = providerManager.codeBackend(for: .github)
            if let ghResult = fetch.ghResult, ghResult.prDataAvailable {
                await ReviewingLabelService.correct(
                    polled: Self.reviewingPolled(ghResult, sessionPRs: fetch.staleFetch.prs),
                    livePRURLs: ReviewingLabelService.protectedPRURLs(appState: appState),
                    viewerLogin: ghResult.viewerLogin, backend: backend, enabled: true)
            }
            // Labels from before crow#1975, until none of the viewer's is left.
            if !oldReviewingLabelsGone {
                oldReviewingLabelsGone = await ReviewingLabelService.cleanUpLabels(
                    livePRURLs: ReviewingLabelService.protectedPRURLs(appState: appState),
                    backend: backend, enabled: true)
            }
        }

        logRefreshSummary(elapsed: Date().timeIntervalSince(startedAt))
    }

    /// Every open PR this poll read the head of, for the `crow/reviewing`
    /// check: the viewer's, the sessions', and the Reviews board's.
    static func reviewingPolled(
        _ gh: BoardPoller.ConsolidatedGitHubResponse, sessionPRs: [ViewerPR]
    ) -> [ReviewingLabel.PolledPR] {
        (gh.viewerPRs + sessionPRs).filter { $0.state == "OPEN" }.map {
            .init(url: $0.url, headSHA: $0.headRefOid, statusBy: $0.reviewingStatusBy)
        } + (gh.reviewRequests + gh.reviewedPRs).filter { !$0.isCompleted }.map {
            .init(url: $0.url, headSHA: $0.headRefOid ?? "", statusBy: $0.reviewingStatusBy)
        }
    }

    /// Read what the apply needs from git, then apply `fetch` with the trial
    /// flags as they are at that moment.
    func applyPolledBoard(
        _ fetch: BoardPoller.BoardPollFetch, polled config: AppConfig, currentConfig: () -> AppConfig?
    ) async {
        // Each clone's `origin`, for the PR-link passes in the apply. Here, so
        // that no await comes between the config read below and the apply.
        if let ghResult = fetch.ghResult, ghResult.prDataAvailable {
            await reconciler.readOrigins(
                viewerPRs: ghResult.viewerPRs, secondPRs: ExperimentFlags.isOn(.threadsChildren, in: config))
        }
        // Trial flags as they are now, not as they were before the fetch
        // (crow#1833): `flag-set` turning `threads.children` off while it ran
        // drops the second-PR offers at once, and the copy read above would
        // bring them back. Read and applied on the main actor with no await
        // between, so either the apply sees the flag off or the drop runs after.
        applyFetchedBoard(fetch, config: Self.withCurrentFlags(config, current: currentConfig()))
    }

    /// `polled` with the trial flags of `current`, the config read again just
    /// before the apply (crow#1833); `polled` as it is when that read fails.
    static func withCurrentFlags(_ polled: AppConfig, current: AppConfig?) -> AppConfig {
        guard let current else { return polled }
        var config = polled
        config.experiments = current.experiments
        return config
    }

    /// One MainActor hop: warnings, `assignedIssues`, PR maps, rate-limit,
    /// auto-create, auto-complete. No provider I/O.
    /// Internal (not private) so tests can drive one apply hop directly.
    func applyFetchedBoard(_ fetch: BoardPoller.BoardPollFetch, config: AppConfig) {
        for event in fetch.githubEvents {
            applyGitHubBackendEvent(event)
        }

        var allIssues = fetch.issues
        if fetch.ghResult?.prDataAvailable == false {
            allIssues = BoardPoller.carryOverPRFields(allIssues, from: appState.assignedIssues)
        }
        appState.assignedIssues = allIssues
        appState.doneIssuesLast24h = fetch.doneCount

        let ticketExcludePatterns = config.defaults.excludeTicketRepos
        let autoCreateCandidates = ticketExcludePatterns.isEmpty
            ? allIssues
            : allIssues.filter { !repoMatchesPatterns($0.repo, patterns: ticketExcludePatterns) }
        boardPoller.detectAutoCreateCandidates(issues: autoCreateCandidates)

        guard let ghResult = fetch.ghResult else { return }

        if let rl = ghResult.rateLimit { appState.githubRateLimit = rl }

        guard ghResult.prDataAvailable else {
            applyIssuesWithoutPRData(ghResult, allIssues: allIssues, staleFetch: fetch.staleFetch, config: config)
            return
        }

        // Session PR link detection runs against open PRs only — we only
        // ever want to attach a fresh link when there's an open PR.
        reconciler.applySessionPRLinks(viewerPRs: ghResult.viewerPRs)

        // Second PRs (crow#1833, `threads.children`): open PRs of the viewer's
        // that a live work session opened but no session holds as its `pr`
        // link, offered to that session as a child. After the pass above, so
        // a PR it just linked is held, not offered.
        let adopt = reconciler.applySecondPROffers(viewerPRs: ghResult.viewerPRs, config: config)
        if !adopt.isEmpty { onAutoAdoptSecondPRs?(adopt) }

        // `complete == false` means at least one provider's follow-up errored
        // (rate limit, exit != 0, parse failure). We thread that through to
        // auto-complete so "PR missing from payload" doesn't get treated as
        // "PR is closed" on a degraded response. Partial-success is allowed:
        // PRs from the working provider still flow through so merged badges
        // can flip even if the other provider failed.
        let staleFetch = fetch.staleFetch
        let allKnownPRs = Self.dedupedByURL(ghResult.viewerPRs + staleFetch.prs)

        applyPRStatuses(viewerPRs: allKnownPRs)
        attribution.updatePRAttributions(viewerPRs: allKnownPRs)

        // Review requests (search result) + cross-reference with review sessions
        appState.isLoadingReviews = true
        var reviews = ghResult.reviewRequests
        for i in reviews.indices {
            if let session = appState.reviewSessions.first(where: {
                appState.links(for: $0.id).contains(where: { $0.linkType == .pr && $0.url == reviews[i].url })
            }) {
                reviews[i].reviewSessionID = session.id
            }
        }
        let allCurrentIDs = Set(reviews.map(\.id))
        let reviewExcludePatterns = config.effectiveExcludeReviewRepos
        if !reviewExcludePatterns.isEmpty {
            reviews = reviews.filter { !repoMatchesPatterns($0.repo, patterns: reviewExcludePatterns) }
        }
        let ignoreLabels = config.defaults.ignoreReviewLabels
        if !ignoreLabels.isEmpty {
            let lowerLabels = Set(ignoreLabels.map { $0.lowercased() })
            reviews = reviews.filter { request in
                !request.labels.contains(where: { lowerLabels.contains($0.name.lowercased()) })
            }
        }
        let currentIDs = Set(reviews.map(\.id))
        let newIDs = currentIDs.subtracting(previousReviewRequestIDs)
        previousReviewRequestIDs = allCurrentIDs
        if !isFirstFetch && !newIDs.isEmpty {
            let newRequests = reviews.filter { newIDs.contains($0.id) }
            onNewReviewRequests?(newRequests)
        }
        isFirstFetch = false
        appState.reviewRequests = reviews
        // How many requested reviews the filters swallowed (CROW-982). The
        // board shows this so "No review requests" can't be mistaken for
        // "GitHub is asking nothing of me" — the #953 failure mode, where
        // `ignoreReviewLabels` hid live requests and the board looked empty.
        appState.hiddenReviewCount = max(0, allCurrentIDs.count - reviews.count)

        // The post-request half of the board (CROW-982, widened by
        // CROW-990). Cross-referenced against review sessions on the same
        // rule as the requested queue, so a PR you reviewed that still has a
        // live session renders under In review rather than jumping straight
        // to a finished heading. Repo/label filters are applied at
        // serialization time via `filteredReviewedPRs` — the same place the
        // requested queue is filtered — so the two lists can't drift apart
        // on which repos are visible.
        //
        // Deliberately outside the notification path: a submitted review is
        // work finished, not work arriving, and chiming `reviewRequested`
        // for it would be a lie.
        var reviewed = ghResult.reviewedPRs
        for i in reviewed.indices {
            if let session = appState.reviewSessions.first(where: {
                appState.links(for: $0.id).contains(where: { $0.linkType == .pr && $0.url == reviewed[i].url })
            }) {
                reviewed[i].reviewSessionID = session.id
            }
        }
        // A PR can legitimately be in both searches (you reviewed it, then
        // the author pushed and re-requested). The requested queue owns it
        // in that case — it is asking for something — so drop the duplicate
        // here rather than letting it render in two groups at once.
        //
        // This can only ever discard an *open* row: the requested search is
        // `review-requested:@me state:open`, so a merged or closed PR is
        // never in `requestedURLs` and a Recently completed row cannot be
        // swallowed by a stale request.
        let requestedURLs = Set(reviews.map(\.url))
        appState.reviewedPRs = reviewed.filter { !requestedURLs.contains($0.url) }
        appState.isLoadingReviews = false

        onReviewRequestsRefreshed?(reviews)

        // Self-review kickoff (CROW-1767). `ghResult.viewerPRs` only: the
        // stale-PR records include other people's PRs.
        if let onSelfReviewCandidates {
            onSelfReviewCandidates(SelfReviewKickoff.candidates(
                viewerPRs: ghResult.viewerPRs,
                workSessionPRURLs: SelfReviewKickoff.workSessionPRURLs(
                    sessions: appState.sessions, links: { appState.links(for: $0) }),
                selfReviews: { config.selfReviews(repoSlug: $0) }))
        }

        completion.syncInReviewSessions(issues: allIssues)
        completion.autoCompleteFinishedSessions(
            openIssues: allIssues.filter { $0.state == "open" },
            closedIssueURLs: Set(ghResult.closedIssues.map(\.url)),
            viewerPRs: allKnownPRs,
            prDataComplete: staleFetch.complete,
            config: config
        )
        completion.autoCompleteFinishedReviews(
            openReviewPRURLs: Set(reviews.map(\.url)),
            prsByURL: Dictionary(allKnownPRs.map { ($0.url, $0) }, uniquingKeysWith: Self.mergePRRecords),
            reviewRequestsByPRURL: Dictionary(reviews.map { ($0.url, $0) }, uniquingKeysWith: { lhs, _ in lhs }),
            prDataComplete: staleFetch.complete,
            selfReviews: { config.selfReviews(repoSlug: $0) },
            viewerLogin: ghResult.viewerLogin
        )

        clearRateLimitWarning()
    }

    /// The issue-side half of `applyFetchedBoard` for a cycle where
    /// `listMonitoredPRs` failed (CROW-1349). The PR-side state — session PR
    /// links, PR statuses, attributions, the review board — keeps its previous
    /// snapshot: empty arrays here mean "unknown", and applying them would
    /// blank the review board and read as every PR disappearing.
    ///
    /// Auto-complete still runs. Issue-only sessions complete on a closed
    /// issue as usual; PR-linked sessions decide only from the stale-PR
    /// follow-up's explicit lookups, and only when it returned cleanly, so
    /// missing PR data never completes a session. The rate-limit warning is
    /// not cleared, since the PR query may be the call that hit the limit.
    private func applyIssuesWithoutPRData(
        _ ghResult: BoardPoller.ConsolidatedGitHubResponse,
        allIssues: [AssignedIssue],
        staleFetch: BoardPoller.StalePRFetchResult,
        config: AppConfig
    ) {
        let knownPRs = Self.dedupedByURL(staleFetch.prs)
        completion.syncInReviewSessions(issues: allIssues)
        completion.autoCompleteFinishedSessions(
            openIssues: allIssues.filter { $0.state == "open" },
            closedIssueURLs: Set(ghResult.closedIssues.map(\.url)),
            viewerPRs: knownPRs,
            prDataComplete: staleFetch.complete,
            config: config
        )
        // Review rounds: the previous requested queue stands in for this
        // cycle's, so a PR still awaiting review is never read as done.
        let reviews = appState.reviewRequests
        completion.autoCompleteFinishedReviews(
            openReviewPRURLs: Set(reviews.map(\.url)),
            prsByURL: Dictionary(knownPRs.map { ($0.url, $0) }, uniquingKeysWith: Self.mergePRRecords),
            reviewRequestsByPRURL: Dictionary(reviews.map { ($0.url, $0) }, uniquingKeysWith: { lhs, _ in lhs }),
            prDataComplete: staleFetch.complete,
            selfReviews: { config.selfReviews(repoSlug: $0) },
            viewerLogin: ghResult.viewerLogin
        )
    }

    private func logRefreshSummary(elapsed: TimeInterval) {
        let elapsedStr = String(format: "%.2fs", elapsed)
        if let rl = appState.githubRateLimit {
            let mins = Int(max(0, rl.resetAt.timeIntervalSinceNow / 60))
            print("[IssueTracker] refresh: \(elapsedStr), GraphQL \(rl.remaining)/\(rl.limit) remaining, resets in \(mins)m")
        } else {
            print("[IssueTracker] refresh: \(elapsedStr)")
        }
    }


    /// Route typed `ProviderError`s from GitHub backends to the matching
    /// IssueTracker UI side-effect (scope warning, rate-limit suspension).
    /// Untyped errors get a console line and otherwise propagate as "this
    /// cycle is degraded" via the caller's nil-return.
    func handleGitHubBackendError(_ error: Error, operation: String) {
        for event in BoardPoller.githubEvents(from: error, operation: operation) {
            applyGitHubBackendEvent(event)
        }
    }

    func applyGitHubBackendEvent(_ event: BoardPoller.GitHubBackendEvent) {
        switch event {
        case .insufficientScope(let scope), .reportScopeWarning(let scope):
            reportScopeWarning(scope)
        case .clearScopeWarning:
            clearScopeWarning()
        case .rateLimited(let stderr):
            _ = handleGraphQLRateLimit(stderr: stderr)
        case .samlRestricted, .reportSAMLWarning:
            // `findRecentPRsForBranches` doesn't recover partial data; route
            // its SAML failures to the same one-time warning instead of
            // spamming the console each cycle. (`prStates` recovers its
            // accessible aliases since #894, so it no longer lands here.)
            reportSAMLWarning()
        case .clearSAMLWarning:
            clearSAMLWarning()
        case .failed(let operation, let message):
            print("[IssueTracker] \(operation) failed: \(message)")
        }
    }


    // MARK: - Mark In Review

    /// Move a session's linked ticket to its board's **In Review** status, then
    /// flip the Crow session to `.inReview`.
    ///
    /// Throws `SessionActionError` rather than swallowing failures: the caller
    /// (the `mark-in-review` RPC, and through it `crow mark-in-review` and the
    /// web menu) has to be able to tell "moved the board" from "did nothing"
    /// (#876 — the contract #816 gave `markIssueDone` / `addMergeLabel`). This
    /// method spent the post-ADR-0010 window with no callers at all, which is
    /// how `mark-in-review` came to be documented as session-status-only.
    ///
    /// Returns a warning sentence — rather than throwing — when the session
    /// transition was the only thing that *could* have happened: the provider
    /// has no board status at all (GitLab), or the issue sits on a board with
    /// no column mapping to In Review. Those are not failures; nothing was ever
    /// going to move, and the caller asked for the session transition too.
    /// Every other provider error throws.
    @discardableResult
    public func markInReview(sessionID: UUID) async throws -> String? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw SessionActionError.sessionNotFound
        }
        // The web menu never offers this for a Manager; match that server-side.
        guard !session.isManager else {
            throw SessionActionError.managerSession("mark-in-review")
        }
        guard let ticketURL = session.effectiveTicketURL(from: appState.links(for: session.id)),
              !ticketURL.isEmpty else {
            throw SessionActionError.noTicketURL("mark-in-review")
        }
        guard let taskProvider = session.provider ?? Validation.detectProviderFromURL(ticketURL) else {
            throw SessionActionError.noProvider("mark-in-review")
        }

        // For Jira, thread the matching workspace's per-project status-name map
        // (#523) so the transition honors a renamed workflow ("In Review" →
        // "Code Review"). For every other provider, resolve provider + host
        // straight from the URL so self-hosted GitLab/Corveil instances are
        // targeted correctly — matching `markIssueDone`. Resolving by bare
        // provider enum, as this method used to, drops the host.
        let backend: TaskBackend
        if taskProvider == .jira {
            backend = providerManager.taskBackend(for: .jira, jira: Self.jiraConfig(forTicket: ticketURL))
        } else {
            backend = providerManager.taskBackend(forURL: ticketURL)
        }

        appState.isMarkingInReview[sessionID] = true
        defer { appState.isMarkingInReview[sessionID] = false }

        // No `.projectBoardStatus` pre-check: a backend without the capability
        // reports exactly that as `.unimplemented` (GitLabTaskBackend does
        // nothing else), and so does GitHub for a board with no In Review
        // column. One rule for one fact, and no capability set to drift from
        // what the backend actually does.
        do {
            try await backend.setTaskStatus(url: ticketURL, status: .inReview)
        } catch ProviderError.unimplemented(let msg) {
            // Not a failure: this provider/board has no In Review status to
            // move to. Throwing here would make `crow mark-in-review` a hard
            // error on every GitLab session, and on every GitHub board whose
            // column is named something other than "In Review"/"Review".
            print("[IssueTracker] markInReview: \(msg)")
            return "Session moved to In Review, but the ticket did not: "
                + "no In Review status is available for \(ticketURL)."
        } catch ProviderError.insufficientScope {
            // `githubScopeWarning` is read by nothing since the app retired
            // (ADR 0010), so the thrown message has to carry the whole fix.
            reportScopeWarning("project")
            throw SessionActionError.providerFailed(
                "GitHub token missing 'project' scope — run `gh auth refresh -s project`")
        } catch let error as ProviderError {
            let detail = Self.providerFailureDetail(error)
            print("[IssueTracker] markInReview failed for \(ticketURL): \(detail)")
            throw SessionActionError.providerFailed(detail)
        } catch {
            let detail = String(error.localizedDescription.prefix(200))
            print("[IssueTracker] markInReview failed for \(ticketURL): \(detail)")
            throw SessionActionError.providerFailed(detail)
        }

        // Update local state — match by URL so it works regardless of provider.
        if let idx = appState.assignedIssues.firstIndex(where: { $0.url == ticketURL }) {
            appState.assignedIssues[idx].projectStatus = .inReview
        }

        print("[IssueTracker] Marked \(ticketURL) as In Review")

        // Flip the Crow session for in-process callers. The RPC handler applies
        // the same transition itself (this callback is nil on a no-tmux host),
        // and `updateSessionStatus` is idempotent, so the overlap is free.
        appState.onSetSessionInReview?(sessionID)
        return nil
    }

    /// Every `setTaskStatus` failure is a typed `ProviderError` (see
    /// `GitHubTaskBackend.classifyGraphQLError`), whose `errorDescription`
    /// (CROW-1352) is the real `gh`/`glab` error, trimmed and log-safe — the
    /// sentence a CLI user reads.
    static func providerFailureDetail(_ error: ProviderError) -> String {
        error.errorDescription ?? ""
    }

    // MARK: - Mark Issue Done

    /// Move a session's linked issue to its done/closed state on the provider
    /// (GitHub/GitLab close the issue; Jira/Corveil transition to the mapped
    /// completed status), then flip the Crow session to `.completed`.
    ///
    /// Throws `SessionActionError` rather than swallowing failures: the caller
    /// (the `mark-issue-done` RPC, and through it `crow mark-issue-done`) has to
    /// be able to distinguish "closed the issue" from "did nothing" (CROW-816).
    public func markIssueDone(sessionID: UUID) async throws {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw SessionActionError.sessionNotFound
        }
        // The web menu never offers this for a Manager; match that server-side.
        guard !session.isManager else {
            throw SessionActionError.managerSession("mark-issue-done")
        }
        guard let ticketURL = session.effectiveTicketURL(from: appState.links(for: session.id)),
              !ticketURL.isEmpty else {
            throw SessionActionError.noTicketURL("mark-issue-done")
        }
        guard let taskProvider = session.provider ?? Validation.detectProviderFromURL(ticketURL) else {
            throw SessionActionError.noProvider("mark-issue-done")
        }

        // For Jira, thread the matching workspace's per-project status-name map
        // (#523) so the transition targets a renamed "Done" workflow status. For
        // every other provider, resolve provider + host straight from the URL so
        // GitLab/Corveil self-hosted instances are targeted correctly.
        let backend: TaskBackend
        if taskProvider == .jira {
            backend = providerManager.taskBackend(for: .jira, jira: Self.jiraConfig(forTicket: ticketURL))
        } else {
            backend = providerManager.taskBackend(forURL: ticketURL)
        }

        appState.isMarkingIssueDone[sessionID] = true
        defer { appState.isMarkingIssueDone[sessionID] = false }

        do {
            try await backend.closeTask(url: ticketURL)
        } catch ProviderError.unimplemented(let msg) {
            print("[IssueTracker] markIssueDone: \(msg)")
            throw SessionActionError.unsupportedByProvider(msg)
        } catch {
            let detail = String(error.localizedDescription.prefix(200))
            print("[IssueTracker] markIssueDone failed for \(ticketURL): \(detail)")
            throw SessionActionError.providerFailed(detail)
        }

        // Reflect locally — match by URL so it works regardless of provider.
        if let idx = appState.assignedIssues.firstIndex(where: { $0.url == ticketURL }) {
            appState.assignedIssues[idx].projectStatus = .done
        }

        // Cosmetic cleanup (#706, #790): a closed issue reads as Done
        // regardless, so drop any lingering no-project fallback status label.
        // Only the labels the issue actually carries are removed — gated on the
        // in-memory labels to avoid a gratuitous API call (and a "not found"
        // failure); best-effort.
        if let issue = appState.assignedIssues.first(where: { $0.url == ticketURL }) {
            let names = Set(issue.labels.map(\.name))
            let stale = TicketStatus.fallbackStatusLabels.filter { names.contains($0) }
            if !stale.isEmpty {
                try? await backend.setLabels(url: ticketURL, add: [], remove: stale)
            }
        }

        print("[IssueTracker] Marked issue done: \(ticketURL)")

        // Flip the Crow session to .completed so the row reflects the closed issue.
        appState.onCompleteSession?(sessionID)
    }

    // MARK: - Transition ticket (session start, resync)

    /// Transition a session's linked ticket to an explicit pipeline `status`,
    /// honoring the per-workspace `jiraStatusMap` for Jira (#523/#529). This is the
    /// app-side entry point for the **session-start → In Progress** transition
    /// that `setup.sh` delegates here via `crow transition-ticket` — `setup.sh`
    /// only owns the GitHub Projects-v2 mutation, so a Jira session never moved
    /// off Backlog before. Capability-gated (`.projectBoardStatus`), so GitLab
    /// (no board status) is a no-op. Best-effort: auth / unavailable-transition
    /// failures are logged and swallowed, because both callers are fire-and-
    /// forget (`setup.sh` at session start, `resyncJira` over every session).
    /// Contrast `markInReview`, whose caller is a user-facing verb and which
    /// therefore reports failures as `SessionActionError` (#876).
    public func transitionTicket(sessionID: UUID, to status: TicketStatus) async {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let ticketURL = session.effectiveTicketURL(from: appState.links(for: session.id)),
              let taskProvider = session.provider ?? Validation.detectProviderFromURL(ticketURL) else { return }

        let backend: TaskBackend
        if taskProvider == .jira {
            backend = providerManager.taskBackend(for: .jira, jira: Self.jiraConfig(forTicket: ticketURL))
        } else {
            backend = providerManager.taskBackend(forURL: ticketURL)
        }
        guard backend.capabilities.contains(.projectBoardStatus) else { return }

        do {
            try await backend.setTaskStatus(url: ticketURL, status: status)
        } catch {
            print("[IssueTracker] transitionTicket(\(status.rawValue)) failed for \(ticketURL): \(error.localizedDescription.prefix(200))")
            return
        }

        if let idx = appState.assignedIssues.firstIndex(where: { $0.url == ticketURL }) {
            appState.assignedIssues[idx].projectStatus = status
        }
        print("[IssueTracker] Transitioned \(ticketURL) to \(status.rawValue)")
    }

    /// One-shot remediation (#529): walk every Jira-backed session and transition
    /// its ticket to the status implied by the Crow session state — fixing tickets
    /// left in Backlog because session-start never transitioned them. Each move
    /// goes through the same graceful-degrade REST path, so tickets already in the
    /// right status (or lacking a valid transition) are no-ops. Returns the number
    /// of sessions it attempted. Drives `crow resync-jira`.
    @discardableResult
    public func resyncJira() async -> Int {
        let targets: [(id: UUID, status: TicketStatus)] = appState.sessions.compactMap { session in
            let ticketURL = session.effectiveTicketURL(from: appState.links(for: session.id))
            let provider = session.provider ?? ticketURL.flatMap(Validation.detectProviderFromURL)
            guard provider == .jira, ticketURL != nil else { return nil }
            let status: TicketStatus
            switch session.status {
            case .inReview: status = .inReview
            case .completed, .archived: status = .done
            case .active, .paused: status = .inProgress
            }
            return (session.id, status)
        }
        for target in targets {
            await transitionTicket(sessionID: target.id, to: target.status)
        }
        print("[IssueTracker] resyncJira: attempted \(targets.count) Jira session(s)")
        return targets.count
    }

    /// Add the `crow:merge` auto-merge label to a session's PR, ensuring the
    /// label exists in the repo first. Capability-gated on `.autoMergeLabel`
    /// (GitHub only today).
    ///
    /// Throws `SessionActionError` rather than swallowing failures, so
    /// `crow add-merge-label` can't report success for a label it never added
    /// (CROW-816).
    ///
    /// Returns a warning sentence when the label landed but auto-merge
    /// provably won't follow — the watcher is off, or the watcher has already
    /// given up on this PR. That is not a failure (`ok` stays true, the label
    /// really is on the PR), but reporting a bare success for a label nothing
    /// will act on is precisely how #888 looked from the outside.
    @discardableResult
    public func addMergeLabel(sessionID: UUID) async throws -> String? {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw SessionActionError.sessionNotFound
        }
        // The web menu never offers this for a Manager; match that server-side.
        guard !session.isManager else {
            throw SessionActionError.managerSession("add-merge-label")
        }
        // Full-stop (crow#1817, `session.autonomy`): the label is how Crow
        // would merge it, so crowd says no here rather than skipping it later.
        if autonomy(for: session)?.mode == .stop {
            throw SessionActionError.fullStop(verb: "add-merge-label")
        }
        guard let prLink = appState.links(for: sessionID).first(where: { $0.linkType == .pr }) else {
            throw SessionActionError.noPRLink("add-merge-label")
        }
        guard let backend = codeBackend(for: session) else {
            throw SessionActionError.noProvider("add-merge-label")
        }
        guard backend.capabilities.contains(.autoMergeLabel) else {
            throw SessionActionError.unsupportedByProvider("auto-merge labels")
        }

        appState.isAddingMergeLabel[sessionID] = true
        defer { appState.isAddingMergeLabel[sessionID] = false }

        let repo = Self.repoSlug(fromPRURL: prLink.url)
        guard !repo.isEmpty else {
            // Without a repo slug we can't `ensureMergeLabel`, and the bare
            // `gh pr edit --add-label` would fail if the label doesn't already
            // exist. Bail loudly rather than silently half-doing the action.
            print("[IssueTracker] addMergeLabel: could not parse repo slug from \(prLink.url)")
            throw SessionActionError.unparseableRepo(prLink.url)
        }
        do {
            try await autoMerge.ensureMergeLabelOnce(repo: repo, backend: backend)
            try await backend.addMergeLabel(prURL: prLink.url)
            CrowLog.info("[Crow] Added crow:merge to \(prLink.url)")
            // `ci:full` is a different action, applied by the approver's
            // `crow-review-pr` skill when `--approve` posts on a PR that
            // already has a `CI Gate` check (CROW-1306). This path only
            // records the author's merge intent.
            // Optimistically flip the merge icon so the user sees the label
            // land immediately, rather than waiting for — and getting stuck
            // behind — the next full poll's snapshot (#838). The sticky marker
            // keeps it lit across a poll that started *before* this add (which
            // would otherwise overwrite `prStatus` with pre-label data) until a
            // fetch confirms the label; `applyPRStatuses` clears it then.
            pendingMergeLabelSessions.insert(sessionID)
            appState.prStatus[sessionID]?.hasMergeLabel = true
            // Targeted re-evaluation so the auto-merge watcher acts on this PR
            // now, with the label present, instead of on the next scheduled
            // poll — without paying for (or being silently skipped by) a full
            // multi-provider board refresh (#931, #888).
            await autoMerge.reevaluateAutoMergeAfterLabel(session: session, prURL: prLink.url)
            // Read the verdict *after* the re-evaluation: that pass is what
            // populates `autoMergeState`, so asking before it would report the
            // previous poll's answer — or nothing at all on a freshly linked
            // PR (#888).
            return autoMergeWarning(sessionID: sessionID)
        } catch {
            let detail = String(error.localizedDescription.prefix(200))
            print("[IssueTracker] addMergeLabel failed for \(prLink.url): \(detail)")
            throw SessionActionError.providerFailed(detail)
        }
    }
}
