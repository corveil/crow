import Foundation
import Observation  // @Observable macro — implicit on Apple SDKs, must be explicit on Linux

/// Check whether a repo name matches any of the given patterns.
/// Supports exact matches and simple glob patterns with `*` (e.g., `org/*`, `*/repo`).
public func repoMatchesPatterns(_ repo: String, patterns: [String]) -> Bool {
    let lowerRepo = repo.lowercased()
    for pattern in patterns {
        let lowerPattern = pattern.lowercased()
        if lowerPattern.contains("*") {
            let parts = lowerPattern.split(separator: "*", maxSplits: 1, omittingEmptySubsequences: false)
            let prefix = String(parts[0])
            let suffix = parts.count > 1 ? String(parts[1]) : ""
            if lowerRepo.hasPrefix(prefix) && lowerRepo.hasSuffix(suffix) {
                return true
            }
        } else if lowerRepo == lowerPattern {
            return true
        }
    }
    return false
}

/// Observable application state shared across the app.
@MainActor
@Observable
public final class AppState {
    public var sessions: [Session] = []
    public var selectedSessionID: UUID?

    /// Whether notification sounds are muted (toggled via sidebar speaker icon).
    public var soundMuted: Bool = false

    /// Whether subtitle rows (ticket title, repo/branch) are hidden in sidebar session rows.
    public var hideSessionDetails: Bool = false

    /// Whether new Claude Code sessions are launched with `--rc` so they can be
    /// controlled from claude.ai / the Claude mobile app. Mirrors `AppConfig.remoteControlEnabled`.
    public var remoteControlEnabled: Bool = false

    /// Whether the Manager terminal launches with `--permission-mode auto` so it
    /// can run `crow`, `gh`, and `git` commands without per-call approval.
    /// Mirrors `AppConfig.managerAutoPermissionMode`. Applies only to the Manager
    /// launch; worker sessions and CLI-spawned terminals are unaffected.
    /// Claude Code 2.1.257–2.1.338 could stall once on an extra-workdir Read
    /// (CROW-1176; removed in 2.1.339, #1673); Crow does not bypass that kind
    /// of prompt. `--permission-prompts none`
    /// is print-mode only and is not emitted (CROW-1215).
    public var managerAutoPermissionMode: Bool = true

    /// Whether sessions launched by the Jobs scheduler start with
    /// `--permission-mode auto` so the job's prompts can run `crow`, `gh`, and
    /// `git` without per-call approval. Mirrors `AppConfig.jobsAutoPermissionMode`.
    /// Applies only to `.job`-kind sessions; manager/review/CLI sessions are unaffected.
    public var jobsAutoPermissionMode: Bool = true

    /// Whether code-review sessions start with `--permission-mode auto` so the
    /// review prompt can run `crow`, `gh`, and `git` without per-call approval.
    /// Mirrors `AppConfig.reviewAutoPermissionMode`. Applies only to
    /// `.review`-kind sessions; manager/work/CLI sessions are unaffected.
    public var reviewAutoPermissionMode: Bool = true

    /// Whether newly launched work coder views start with
    /// `--permission-mode auto` (auto-accept) instead of plan mode. Mirrors
    /// `AppConfig.coderViewAutoPermissionMode`. Applies only to `.work`-kind
    /// sessions; manager/review/job sessions are unaffected (#586).
    public var coderViewAutoPermissionMode: Bool = false

    /// `true` when the Manager's `claude` process has exited (crash, kill, OOM)
    /// and has not yet been restarted. Drives the "Manager process exited" banner
    /// and enables the "Restart Manager" action. Reset when the Manager relaunches.
    public var managerProcessExited: Bool = false

    /// `true` while Crow auto-recovers from a tmux server crash (#588): set at
    /// detection, cleared once every tracked terminal settles (`.shellReady`
    /// or `.timedOut`) or by a fallback timeout. Drives the crash-specific
    /// "tmux server crashed — reconnecting and resuming…" terminal overlay.
    public var tmuxCrashRecovering: Bool = false

    /// The agent seeded into new sessions when the caller doesn't pick one.
    /// Mirrors `AppConfig.defaultAgentKind` so creation flows can read the
    /// current default without a config round-trip.
    public var defaultAgentKind: AgentKind = .claudeCode

    /// Per-action agent overrides keyed by `SessionKind.rawValue`. Mirrors
    /// `AppConfig.agentsByKind`. Empty means every kind falls back to
    /// `defaultAgentKind` (CROW-421).
    public var agentsByKind: [String: AgentKind] = [:]

    /// Resolve the agent that should drive a newly-created session of the
    /// given kind. Prefers an `agentsByKind` override and falls back to
    /// `defaultAgentKind` when no override is set (CROW-421, CROW-433).
    public func agentKind(for sessionKind: SessionKind) -> AgentKind {
        return agentsByKind[sessionKind.rawValue] ?? defaultAgentKind
    }

    /// Mirror the agent-selection config (`defaultAgentKind` + `agentsByKind`)
    /// into runtime state so `agentKind(for:)` resolves the just-saved value
    /// without a config reload (CROW-733). The single choke point every
    /// config→state sync site funnels through, so no save path can leave the
    /// mirror stale. `sdkRuntime` comes along for the choice behind
    /// ``runsWithoutAsking(_:)`` (crow#2039).
    public func applyAgentConfig(_ config: AppConfig) {
        defaultAgentKind = config.defaultAgentKind
        agentsByKind = config.agentsByKind
        sdkRuntimeSettings = config.sdkRuntime
    }

    /// Mirrors `AppConfig.sdkRuntime`. Only for what a session is shown and
    /// first given: a runner's start reads the config itself.
    public private(set) var sdkRuntimeSettings = SDKRuntimeSettings()

    /// Whether the operator chose for this session's agent and kind to run
    /// without asking (``SDKRuntimeSettings/runsWithoutAsking(agent:kind:)``).
    public func runsWithoutAsking(_ session: Session) -> Bool {
        sdkRuntimeSettings.runsWithoutAsking(agent: session.agentKind, kind: session.kind)
    }

    /// Terminal IDs whose Claude Code was launched with `--rc` — drives the
    /// per-session indicator badge. Survives toggle changes so existing sessions
    /// keep showing the badge until they're restarted.
    public var remoteControlActiveTerminals: Set<UUID> = []

    /// Worktrees keyed by session ID.
    public var worktrees: [UUID: [SessionWorktree]] = [:]

    /// Links keyed by session ID.
    public var links: [UUID: [SessionLink]] = [:]

    /// Terminals keyed by session ID.
    public var terminals: [UUID: [SessionTerminal]] = [:]

    /// Active terminal tab per session.
    public var activeTerminalID: [UUID: UUID] = [:]

    // MARK: - Manager Session

    /// Fixed UUID for the always-present manager session.
    nonisolated public static let managerSessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    /// Fixed UUID for the ticket board tab.
    nonisolated public static let ticketBoardSessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// Fixed UUID for the review board tab.
    nonisolated public static let reviewBoardSessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    /// Legacy fixed UUID for the removed standalone-terminals page. Retained
    /// only so persisted terminal rows from that feature can be identified and
    /// purged on load (multiple Manager sessions replaced standalone terminals).
    nonisolated public static let globalTerminalSessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!

    /// Fixed UUID for the efficiency scorecard tab (ADR 0008 v1, #710).
    nonisolated public static let scorecardSessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!

    /// The primary (back-compat) Manager session identified by the well-known UUID.
    public var managerSession: Session? {
        sessions.first { $0.id == Self.managerSessionID }
    }

    /// All Manager-kind sessions (primary + any additional ones).
    public var managerSessions: [Session] {
        sessions.filter { $0.isManager }
    }

    /// Whether the session with the given id is a Manager. When the session row
    /// isn't loaded yet (e.g. during terminal creation before it's inserted) the
    /// fallback only recognizes the well-known *primary* UUID — a not-yet-loaded
    /// non-primary manager id returns `false`, so callers must not rely on this
    /// for non-primary managers pre-load.
    public func isManagerSession(_ id: UUID) -> Bool {
        if let session = sessions.first(where: { $0.id == id }) { return session.isManager }
        return id == Self.managerSessionID
    }

    // MARK: - Issue Tracking

    /// Issues assigned to the current user across all workspaces.
    public var assignedIssues: [AssignedIssue] = []
    public var isLoadingIssues: Bool = false

    /// Number of issues completed (closed) in the last 24 hours.
    public var doneIssuesLast24h: Int = 0

    /// Currently selected pipeline filter on the ticket board (nil = show all).
    public var selectedTicketStatus: TicketStatus? = .inProgress

    /// Text search for ticket board filtering.
    public var ticketSearchText: String = ""

    /// Sort order for the ticket board.
    public var ticketSortOrder: TicketSortOrder = .updatedDesc

    // MARK: - Scorecard (ADR 0008)

    /// Read-only mirror of the store's persisted per-session analytics
    /// snapshots, keyed by session UUID string — hydrated by SessionService on
    /// load and kept in sync as snapshots are written. The efficiency
    /// scorecard (#710) computes entirely from this; the web client cannot read
    /// the store directly.
    public var analyticsSnapshots: [String: SessionAnalyticsSnapshot] = [:]

    /// Read-only mirror of the store's persisted PR→session attributions
    /// (#693/#694), keyed by PR URL — hydrated by SessionService on load and
    /// resynced by IssueTracker after every attribution write. The
    /// scorecard counts its weekly merges, reverts and named fixes from
    /// this; the web client cannot read the store directly.
    public var prAttributions: [String: PRSessionAttribution] = [:]

    /// Read-only mirror of the store's persisted attention snapshots
    /// (crow#1812), keyed by session UUID string: each session's attention
    /// record as of its completion, PR merge or deletion. Hydrated by
    /// SessionService on load and kept in sync as snapshots are written. The
    /// Scorecard's Attention block reads it with `prAttributions` and the live
    /// sessions; the web client cannot read the store directly.
    public var attentionSnapshots: [String: SessionAttentionSnapshot] = [:]

    /// Read-only mirror of the store's persisted Manager weekly usage rollups
    /// (#745), keyed by week-start "yyyy-MM-dd" — hydrated by SessionService
    /// on load and resynced by `refreshManagerUsage`. Rendered by the
    /// scorecard as a separate, ungraded bucket; the web client cannot read the
    /// store directly.
    public var managerUsageWeekly: [String: ManagerWeeklyUsage] = [:]

    /// The current ISO week's rollup for one Manager (CROW-1439) — the row the
    /// Scorecard's Manager Usage card renders for that week, and the source of
    /// the Manager's header analytics strip, so the two can never disagree.
    /// Nil until the week has a row (a fresh week before its first datapoint
    /// or refresh, or telemetry off). Only the composite `"yyyy-MM-dd|<uuid>"`
    /// key is consulted: `refreshManagerUsage` always writes that shape, and
    /// bare legacy keys only ever describe weeks from before CROW-983.
    public func currentManagerWeek(for sessionID: UUID, now: Date = Date()) -> ManagerWeeklyUsage? {
        let calendar = ManagerWeeklyUsage.weekCalendar()
        guard let week = ManagerWeeklyUsage.week(containing: now, calendar: calendar) else { return nil }
        let key = ManagerWeeklyUsage.storeKey(
            weekStart: week.start, sessionID: sessionID, calendar: calendar)
        return managerUsageWeekly[key]
    }

    /// Apply a freshly recomputed current-week aggregate for a Manager
    /// (CROW-1439), called on every OTLP datapoint. A Manager's live aggregate
    /// is week-to-date, never lifetime: the un-windowed total for a permanent
    /// session grows without bound and silently shrinks as rows age out of
    /// telemetry retention.
    ///
    /// Writes the in-memory mirror only, not the store: the analytics half of
    /// a rollup is recomputable from telemetry.db, and the hourly / launch
    /// `refreshManagerUsage` persists it. `compactionCount` is carried over
    /// from the existing row — it is accumulated at event time and cannot be
    /// recomputed. An empty aggregate writes no row, so an all-zeros week stays
    /// absent (the strip's empty state) rather than becoming a zero row on the
    /// Scorecard.
    public func applyLiveManagerWeek(
        _ analytics: SessionAnalytics, for sessionID: UUID, weekStart: Date,
        calendar: Calendar = ManagerWeeklyUsage.weekCalendar()
    ) {
        hookState(for: sessionID).analytics = analytics
        guard !analytics.isEmpty else { return }
        let key = ManagerWeeklyUsage.storeKey(
            weekStart: weekStart, sessionID: sessionID, calendar: calendar)
        managerUsageWeekly[key] = ManagerWeeklyUsage(
            weekStart: weekStart, analytics: analytics, sessionID: sessionID,
            compactionCount: managerUsageWeekly[key]?.compactionCount)
    }

    /// Live telemetry capture health (#745): refreshed at launch and on
    /// manual rebuild, with `lastReceivedAt` bumped as data arrives. Nil when
    /// telemetry is disabled or hasn't started.
    public var telemetryCaptureStatus: TelemetryCaptureStatus?

    /// Diagnostics for snapshot writes skipped because analytics read empty
    /// (#745 item 3) — surfaces the previously silent drop in
    /// `writeAnalyticsSnapshot`. Ephemeral; resets each launch.
    public var analyticsSnapshotSkipCount: Int = 0
    public var lastAnalyticsSnapshotSkipAt: Date?

    /// Manual "Rebuild scorecard" action (#745): backfills snapshots from
    /// telemetry.db and refreshes the Manager rollups + capture status.
    /// AppDelegate wires this to its `rebuildScorecard()`.
    public var onRebuildScorecard: (() async -> Void)?
    /// True while a rebuild is running; drives the scorecard button's
    /// spinner/disabled state.
    public var isRebuildingScorecard: Bool = false

    /// Lists the repos available to a workspace, as `owner/repo` slugs, by
    /// expanding its `alwaysInclude` specs against the provider — along with any
    /// specs that couldn't be resolved. Wired in AppDelegate; used by the Jobs
    /// form's repo picker.
    public var onListWorkspaceRepos: ((WorkspaceInfo) async -> WorkspaceRepoListing)?

    /// Called when the user clicks the gear icon in the sidebar toolbar.
    /// AppDelegate wires this to its `showSettings()` method.
    public var onShowSettings: (() -> Void)?

    // MARK: - PR & Tool Status

    /// PR status per session (pipeline, review, merge readiness).
    /// Must be cleaned up when a session is deleted (see `SessionService.deleteSession`).
    public var prStatus: [UUID: PRStatus] = [:]

    /// Direct merges whose optimistic `prStatus` no board poll has confirmed
    /// yet (CROW-1602). The merge path writes both; `applyPRStatuses` keeps the
    /// status merged over a stale poll and drops the mark once a fetch
    /// confirms it (see `PendingMergedPR`). In-memory only, like
    /// `autoMergeState`, and cleared alongside `prStatus` when a session is
    /// deleted.
    public var pendingMergedPRs: [UUID: PendingMergedPR] = [:]

    /// What the auto-merge watcher concluded about each session's PR on the
    /// last poll (#888). In-memory only and deliberately absent from
    /// `DaemonStateSnapshot`: it is re-derived from scratch every poll, so
    /// persisting it would only let a stale verdict outlive its cause — a
    /// "permanently blocked" chip surviving the repo setting that caused it is
    /// worse than no chip at all. Cleared alongside `prStatus` when a session
    /// is deleted (see `SessionService.deleteSession`).
    public var autoMergeState: [UUID: AutoMergeState] = [:]

    /// What the auto-rebase watcher concluded about each session's branch on
    /// its last attempt (#944). Same lifetime rules as `autoMergeState` above:
    /// in-memory only, deliberately absent from `DaemonStateSnapshot` because
    /// it is re-derived every poll, and cleared alongside `prStatus` when a
    /// session is deleted (see `SessionService.deleteSession`).
    public var autoRebaseState: [UUID: AutoRebaseState] = [:]

    /// Sessions whose "changes requested" review Crow has stopped prompting
    /// about (crow#1919), so they wait on the operator. In-memory only: each
    /// poll derives it again from the PR and the count kept on its link.
    /// Cleared alongside `prStatus` when a session is deleted.
    public var reviewPromptStops: [UUID: ReviewPromptStop] = [:]

    /// Ask me sessions whose PR is approved, so they wait on the operator
    /// (crow#1977). In-memory only: each poll derives it again. Read it through
    /// `SessionAutonomyJSON`, which drops one whose setting changed since the poll.
    public var mergeAsks: [UUID: MergeAsk] = [:]

    // MARK: - Review Requests

    /// PRs where the current user has been requested as a reviewer.
    public var reviewRequests: [ReviewRequest] = []
    public var isLoadingReviews: Bool = false
    /// Whether a board poll has read the reviews since crowd started. Until one
    /// has, an empty `reviewRequests` means "not read yet", not "none"
    /// (crow#1928). In-memory only, like the lists it describes.
    public var reviewsLoaded: Bool = false

    /// PRs the viewer has reviewed that are **no longer** in the requested
    /// queue, from the separate `reviewed-by:@me` searches (CROW-982, widened by
    /// CROW-990). Disjoint from `reviewRequests`: submitting a review clears the
    /// pending request, so a reviewed PR drops out of `review-requested:@me`
    /// entirely and this is the only place it survives.
    ///
    /// Feeds two of the board's groups, and `ReviewGroup.classify` decides which
    /// per row: still open with a changes-requested/commented verdict →
    /// **Waiting on author**; merged, closed, or approved inside the window →
    /// **Recently completed**.
    ///
    /// Stored unbounded-by-time and trimmed at serialization time
    /// (`ReviewsPayload`), so the cutoff tracks the clock rather than the poll.
    /// The provider caps the underlying searches at 50 rows each, so this stays
    /// small without further pruning.
    public var reviewedPRs: [ReviewRequest] = []

    /// How many `review-requested:@me` PRs the repo/label filters hid this poll.
    ///
    /// Surfaced on the board because silence here was half of #953: with
    /// `ignoreReviewLabels`/`excludeReviewRepos` set, real requested reviews
    /// vanished and the board read "No review requests" while GitHub's queue
    /// was not empty. A count makes hidden ≠ absent.
    public var hiddenReviewCount: Int = 0

    /// Open second-PR offers per session (crow#1833): PRs a live work
    /// session opened that no session watches. Worked out again by the PR-link
    /// pass on every poll, so they are kept in memory only. `list-sessions`
    /// carries them as `pr_offers`, and `crow pr-offer list` reads them.
    public var prOffers: [UUID: [SessionPROffer]] = [:]

    public var excludeReviewRepos: [String] = []
    public var excludeTicketRepos: [String] = []
    public var ignoreReviewLabels: [String] = []

    public var filteredReviewRequests: [ReviewRequest] {
        applyReviewFilters(reviewRequests)
    }

    /// `reviewedPRs` under the same repo/label filters. A repo you excluded from
    /// the board shouldn't reappear once you review something in it.
    public var filteredReviewedPRs: [ReviewRequest] {
        applyReviewFilters(reviewedPRs)
    }

    private func applyReviewFilters(_ requests: [ReviewRequest]) -> [ReviewRequest] {
        var result = requests
        if !excludeReviewRepos.isEmpty {
            result = result.filter { !repoMatchesPatterns($0.repo, patterns: excludeReviewRepos) }
        }
        if !ignoreReviewLabels.isEmpty {
            let lowerLabels = Set(ignoreReviewLabels.map { $0.lowercased() })
            result = result.filter { request in
                !request.labels.contains(where: { lowerLabels.contains($0.name.lowercased()) })
            }
        }
        return result
    }

    /// IDs of review requests the user has already seen (for badge count).
    public var seenReviewRequestIDs: Set<String> = []

    /// Number of unseen review requests (for sidebar badge).
    public var unseenReviewCount: Int {
        filteredReviewRequests.filter { !seenReviewRequestIDs.contains($0.id) }.count
    }

    /// Whether the VS Code `code` CLI is available on this system.
    public var vsCodeAvailable: Bool = false

    /// Runtime dependencies that were not found at startup (e.g., "gh", "git", "claude").
    public var missingDependencies: [String] = []

    /// Non-fatal GitHub auth warning surfaced in Settings. `nil` means no warning.
    /// Set by `IssueTracker` when the token lacks a required scope; cleared on next success.
    public var githubScopeWarning: String?

    /// Non-fatal GitHub SAML warning surfaced in Settings. `nil` means no warning.
    /// Set by `IssueTracker` when an org's SAML enforcement blocks the OAuth
    /// token (accessible-org tickets still load); cleared on the next poll with
    /// no SAML restriction.
    public var githubSAMLWarning: String?

    /// Last observed GitHub GraphQL rate-limit snapshot. `nil` before the first
    /// successful query. Populated from the `rateLimit` block on each refresh.
    public var githubRateLimit: GitHubRateLimit?

    /// Non-fatal rate-limit warning surfaced in Settings. `nil` when not throttled.
    /// Set by `IssueTracker` when polling is suspended; cleared on next success.
    public var rateLimitWarning: String?

    /// Non-fatal warning surfaced in Settings when the per-launch
    /// `corveil skill install` run fails (CROW-482). `nil` means the install
    /// either succeeded or wasn't attempted (no path configured). Set by
    /// `AppDelegate.launchMainApp` from the `Scaffolder` result.
    public var corveilSkillInstallWarning: String?

    /// Terminal readiness state per terminal ID.
    public var terminalReadiness: [UUID: TerminalReadiness] = [:]

    /// Work-session agent terminals whose agent is known to have exited: the
    /// pane fell back to a shell, or a relaunch never brought an agent up
    /// (CROW-1540). Folded into `agent_state` as `exited`, so the card says so
    /// even when tmux can't be read. In memory: the exit monitor re-reads every
    /// pane after a `crowd` restart. Cleared when an agent owns the pane again
    /// or a new launch is typed.
    public var agentExitedTerminals: [UUID: AgentExitMark] = [:]
    /// The releases that wait on the operator (crow#2017), newest first, as
    /// crowd last read the records.
    public var releaseWaits: [ReleaseWait] = []

    /// SDK sessions whose turn was stopped (Stop or Force stop, by
    /// `AgentInputRouter.interrupt`), each with when, until the next message
    /// from the operator, another session or MCP reaches the session's agent
    /// (crow#1831). A child notice waits on it, so a Stop isn't undone by
    /// Crow's own prompt starting the next turn. In memory: a `crowd` restart
    /// forgets it, and the waiting notices with it, so news that arrives
    /// after the restart can start the session's next turn.
    public var agentStoppedAt: [UUID: Date] = [:]

    /// Terminal IDs eligible for auto-launch of `claude --continue`.
    /// Only restored (hydrated) and recovered orphan terminals are added here,
    /// not brand-new terminals created via the `new-terminal` RPC.
    public var autoLaunchTerminals: Set<UUID> = []

    /// Pending agent launch command per terminal ID, for brand-new managed
    /// terminals created via `new-terminal --command`. The command is NOT
    /// pasted immediately (that races the shell's line editor — issue #408);
    /// it is held here until the readiness sentinel fires `.shellReady`, at
    /// which point `SessionService.wireTerminalReadiness` pastes it. In-memory
    /// only — never persisted, so a relaunch can't re-paste a stale command.
    public var pendingLaunchCommands: [UUID: String] = [:]

    // MARK: - Hook Events (per-session Observable wrappers)

    /// Per-session hook state. Using @Observable class wrappers so mutations to one
    /// session's state only invalidate views reading THAT session — not all sessions.
    /// (Plain dictionaries with @Observable cause ALL readers to re-render on any key change.)
    private var _sessionState: [UUID: SessionHookState] = [:]

    /// Get or create the hook state for a session. Views should hold the returned reference
    /// to benefit from scoped observation.
    public func hookState(for sessionID: UUID) -> SessionHookState {
        if let existing = _sessionState[sessionID] { return existing }
        let new = SessionHookState()
        _sessionState[sessionID] = new
        return new
    }

    /// Look up a session's hook state without creating one. Use this for
    /// read-only paths (e.g. snapshotting analytics at session end) so idle
    /// sessions don't get empty `SessionHookState` objects instantiated —
    /// which would also leak idle entries into `allHookStateSnapshots()`.
    public func existingHookState(for sessionID: UUID) -> SessionHookState? {
        _sessionState[sessionID]
    }

    /// True once crowd's SDK session status publisher has started (#1621):
    /// the runners are reattached and the event store is loaded. Before it,
    /// an SDK session with nothing published isn't known yet; after it, one
    /// with nothing published has had no runner and no events (created, not
    /// started), so it reads as having no runner.
    public var runtimeStatusPublishing = false

    /// Remove hook state for a deleted session.
    public func removeHookState(for sessionID: UUID) {
        _sessionState.removeValue(forKey: sessionID)
    }

    /// Reset live hook signals for a session whose agent pane was torn down
    /// and relaunched. No-op when the session never had hook state (do not
    /// instantiate an empty wrapper just to clear it).
    public func resetHookStateForAgentRelaunch(sessionID: UUID) {
        existingHookState(for: sessionID)?.resetForAgentRelaunch()
    }

    /// Mark that an agent launch was just typed into this session's pane, so
    /// `agent_state` reads `starting` until the agent's first hook (CROW-1475).
    /// Creates the hook state: a fresh session has none yet, and its launch
    /// is exactly the case to mark.
    public func noteAgentLaunch(sessionID: UUID) {
        let state = hookState(for: sessionID)
        state.agentLaunchPending = true
        state.agentLaunchedAt = Date()
        state.agentAnnouncedAt = nil
        // A new launch is a new chance: `starting` until it announces itself
        // or the exit monitor's relaunch timeout marks it again (CROW-1540).
        for terminal in terminals(for: sessionID) {
            agentExitedTerminals.removeValue(forKey: terminal.id)
        }
    }

    /// Mark `terminalID`'s agent as exited (CROW-1540). Returns true when the
    /// caller should notify now: `notify` was asked for and this exit hasn't
    /// been announced yet. So one exit notifies once, however many prompts
    /// are held against it, and a mark made silently (an exit already there
    /// when `crowd` started) can still be announced by the first held prompt.
    @discardableResult
    public func markAgentExited(terminalID: UUID, notify: Bool, now: Date = Date()) -> Bool {
        var mark = agentExitedTerminals[terminalID] ?? AgentExitMark(since: now)
        let announce = notify && !mark.notified
        if announce { mark.notified = true }
        agentExitedTerminals[terminalID] = mark
        return announce
    }

    /// An agent owns `terminalID`'s pane again (CROW-1540).
    public func clearAgentExited(terminalID: UUID) {
        agentExitedTerminals.removeValue(forKey: terminalID)
    }

    /// Snapshot every session's color-driving hook state for persistence (#367).
    public func allHookStateSnapshots() -> [UUID: PersistedHookState] {
        _sessionState.mapValues { $0.persistedSnapshot }
    }

    /// Seed a session's hook state from a persisted snapshot on launch, so the
    /// sidebar status colors are correct before any live hook event arrives.
    public func restoreHookState(_ snapshot: PersistedHookState, for sessionID: UUID) {
        hookState(for: sessionID).apply(snapshot)
    }

    /// Called when user clicks "Start Working" for multiple selected issues (batch mode).
    public var onBatchWorkOnIssues: (([String]) -> Void)?  // receives array of issue URLs

    /// Called when user clicks "Start Review" for multiple selected PR review requests (batch mode).
    public var onBatchStartReview: (([String]) -> Void)?  // receives array of PR URLs

    /// Called when a session's agent finishes its turn (ADR 0054), with its
    /// last message when the finish hook carried one. An SDK session's is nil:
    /// its reply is in the event store.
    @ObservationIgnored
    public var onAgentDone: ((_ sessionID: UUID, _ response: String?) -> Void)?

    /// Called to launch the coding agent in a terminal that just became ready.
    public var onLaunchAgent: ((UUID) -> Void)?  // receives terminal ID

    /// Called to relaunch the Manager's `claude` process after it exited, while
    /// preserving the Manager session identity. Wired to `SessionService.restartManager`.
    public var onRestartManager: (() -> Void)?

    /// Called from the "Restart tmux Server" menu item (after confirmation) to
    /// kill the tmux server and rebuild every terminal surface. Wired to
    /// `SessionService.restartTmuxServer`.
    public var onRestartTmuxServer: (() -> Void)?

    /// Called when the user clicks "Retry" on a terminal whose tmux readiness
    /// watch timed out before the shell signaled it was interactive.
    public var onRetryReadiness: ((UUID) -> Void)?  // receives terminal ID

    /// Called when the user clicks "Copy diagnostics" on a terminal whose
    /// tmux readiness watch timed out. The handler captures a multi-section
    /// bundle (wrapper log, pane capture, ps tree, sentinel state) and
    /// places it on the clipboard (issue #256).
    public var onCopyDiagnostics: ((UUID) -> Void)?  // receives terminal ID

    /// Called to add a new plain-shell terminal tab to a session.
    public var onAddTerminal: ((UUID) -> Void)?  // receives session ID

    /// Called to close a non-managed terminal tab.
    public var onCloseTerminal: ((UUID, UUID) -> Void)?  // receives (sessionID, terminalID)

    /// Called to rename a terminal tab.
    public var onRenameTerminal: ((UUID, UUID, String) -> Void)?  // receives (sessionID, terminalID, newName)

    /// Called to rename a session (used for non-primary Manager rows).
    public var onRenameSession: ((UUID, String) -> Void)?  // receives (sessionID, newName)

    // MARK: - Closures wired by AppDelegate

    /// Called to delete a session and clean up its worktrees.
    public var onDeleteSession: ((UUID) async throws -> Void)?

    /// Called to mark a session as completed.
    public var onCompleteSession: ((UUID) -> Void)?

    /// Called to update session status to .inReview (persists to store).
    public var onSetSessionInReview: ((UUID) -> Void)?

    /// Called to lock/unlock a session, exempting it from the retention cleanup
    /// reaper. Receives (sessionID, locked). Persists to store (CROW-573).
    public var onSetLocked: ((UUID, Bool) -> Void)?

    /// Whether a given session is currently being marked as "In Review" (loading state).
    /// Must be cleaned up when a session is deleted (see `SessionService.deleteSession`).
    public var isMarkingInReview: [UUID: Bool] = [:]

    /// Whether a session's linked issue is currently being closed/transitioned to
    /// done (loading state). Cleaned up when a session is deleted.
    public var isMarkingIssueDone: [UUID: Bool] = [:]

    /// Whether a session's PR is currently being labeled with `crow:merge` (loading state).
    /// Must be cleaned up when a session is deleted (see `SessionService.deleteSession`).
    public var isAddingMergeLabel: [UUID: Bool] = [:]

    /// Sessions whose async deletion (worktree teardown, branch removal, persistence)
    /// is currently in progress. Set on the main actor at the start of
    /// `SessionService.deleteSession` and cleared when the session is fully removed.
    public var isDeletingSession: [UUID: Bool] = [:]

    /// Most recent delete-cleanup error for a session, surfaced inline on the row
    /// so failures aren't silent. Auto-cleared after a short delay or on retry.
    public var sessionDeletionError: [UUID: String] = [:]

    /// Called to open a session's primary worktree in VS Code.
    public var onOpenInVSCode: ((UUID) -> Void)?

    /// Called to open a terminal at a session's primary worktree path.
    public var onOpenTerminal: ((UUID) -> Void)?

    /// Called when the sound mute toggle is changed.
    public var onSoundMutedChanged: ((Bool) -> Void)?

    // MARK: - Computed Properties

    public var selectedSession: Session? {
        guard selectedSessionID != Self.ticketBoardSessionID,
              selectedSessionID != Self.reviewBoardSessionID,
              selectedSessionID != Self.scorecardSessionID else { return nil }
        return sessions.first { $0.id == selectedSessionID }
    }

    public var activeSessions: [Session] {
        sessions.filter { $0.status == .active && $0.kind == .work }
    }

    public var jobSessions: [Session] {
        sessions.filter { $0.status == .active && $0.kind == .job }
    }

    public var inReviewSessions: [Session] {
        sessions.filter { $0.status == .inReview && !$0.isManager }
    }

    public var completedSessions: [Session] {
        sessions.filter { ($0.status == .completed || $0.status == .archived) && !$0.isManager }
    }

    public var reviewSessions: [Session] {
        sessions.filter { $0.kind == .review && $0.status != .completed && $0.status != .archived }
    }

    public func worktrees(for sessionID: UUID) -> [SessionWorktree] {
        worktrees[sessionID] ?? []
    }

    /// Resolve a session UUID by matching against the worktree path of every
    /// known session. Returns the first match, or `nil` if no session has a
    /// worktree at the given path. Used by the hook-event RPC handler when
    /// the agent (e.g. Codex) doesn't carry the session UUID in its hook
    /// invocation — the `cwd` field of the payload is matched against
    /// worktree paths to recover the session.
    ///
    /// Prefer `sessionIDs(forWorktreePath:)` where the answer decides routing:
    /// `worktrees` is a dictionary, so "the first match" is a nondeterministic
    /// pick when two sessions share a path — reachable through orphan recovery
    /// and a `setup.sh` retry.
    public func sessionID(forWorktreePath path: String) -> UUID? {
        sessionIDs(forWorktreePath: path).first
    }

    /// Every session with a worktree registered at `path`.
    ///
    /// Normally zero or one. More than one is reachable — orphan recovery can
    /// mint a second session for a path it already knows, a `setup.sh` retry
    /// without `--session-id` re-runs `new-session` against the same worktree,
    /// and a multi-repo session registers a secondary repo's *main clone* as a
    /// worktree row, which a second such session registers again. Callers that
    /// route on this must decide what an ambiguous answer means rather than
    /// accept a coin flip; `sessionID(forWorktreePath:)` takes whichever the
    /// dictionary yields first.
    ///
    /// Both sides are `standardizingPath`-normalized: an agent's reported cwd
    /// and the stored row can disagree on spelling (trailing slash, `/tmp` vs
    /// `/private/tmp`), and `LaunchScaffold.repairStaleHooks` already normalizes
    /// its own view of the same data — routing and repair disagreeing about who
    /// owns a directory is the failure this avoids.
    ///
    /// Manager sessions have no `SessionWorktree` row. Extra Managers isolate
    /// their project identity under `{devRoot}/.crow/managers/<uuid>` (CROW-1281),
    /// so hook cwd-resolution must also match the agent terminal's cwd — otherwise
    /// a Codex-style global hook with no baked `--session` would drop every extra
    /// Manager event.
    ///
    /// Ordered by session id so the result is stable across processes.
    public func sessionIDs(forWorktreePath path: String) -> [UUID] {
        let wanted = (path as NSString).standardizingPath
        var ids = Set(
            worktrees
                .filter { _, wts in
                    wts.contains { ($0.worktreePath as NSString).standardizingPath == wanted }
                }
                .keys
        )
        for session in sessions where session.isManager {
            if let cwd = terminals[session.id]?.first(where: { $0.command != nil })?.cwd
                ?? terminals[session.id]?.first?.cwd,
               (cwd as NSString).standardizingPath == wanted {
                ids.insert(session.id)
            }
        }
        return ids.sorted { $0.uuidString < $1.uuidString }
    }

    /// The session's **primary** links: ticket, PR, repo and the custom links
    /// added without `--secondary`. Every controller reads links through
    /// here, so a secondary link (crow#1757) never drives status, a ticket, a
    /// PR, auto-merge or auto-rebase. `allLinks(for:)` has both kinds.
    public func links(for sessionID: UUID) -> [SessionLink] {
        (links[sessionID] ?? []).filter { !$0.isSecondary }
    }

    /// Every link of the session, primary and secondary, in the order they
    /// were added. For `list-links` and the link RPCs, never for automation.
    public func allLinks(for sessionID: UUID) -> [SessionLink] {
        links[sessionID] ?? []
    }

    /// The session's secondary links to show (crow#1757): not hidden, and not
    /// the URL of one of its primary links or its ticket, which the header
    /// already shows. Pinned first, then newest first.
    public func visibleSecondaryLinks(for sessionID: UUID) -> [SessionLink] {
        let all = links[sessionID] ?? []
        var shown = Set(all.filter { !$0.isSecondary }.map { SessionLinkCapture.dedupeKey($0.url) })
        if let ticket = sessions.first(where: { $0.id == sessionID })?.ticketURL {
            shown.insert(SessionLinkCapture.dedupeKey(ticket))
        }
        let secondary = all.enumerated().filter { _, link in
            link.isSecondary && !link.isHidden && !shown.contains(SessionLinkCapture.dedupeKey(link.url))
        }
        return secondary.sorted { a, b in
            if a.element.isPinned != b.element.isPinned { return a.element.isPinned }
            return a.offset > b.offset
        }.map(\.element)
    }

    public func terminals(for sessionID: UUID) -> [SessionTerminal] {
        terminals[sessionID] ?? []
    }

    /// tmux window index for the session-switcher preview card (CROW-976).
    /// Prefers the session's active terminal when it has a tmux binding,
    /// otherwise the first terminal with a binding.
    public func terminalPreviewWindowIndex(for sessionID: UUID) -> Int? {
        let terms = terminals(for: sessionID)
        if let activeID = activeTerminalID[sessionID],
           let active = terms.first(where: { $0.id == activeID }),
           let binding = active.tmuxBinding {
            return binding.windowIndex
        }
        return terms.first(where: { $0.tmuxBinding != nil })?.tmuxBinding?.windowIndex
    }

    /// Whether a session has a managed Claude Code terminal that quick
    /// actions can be dispatched into. The dispatcher in AppDelegate
    /// re-checks the surface state before sending; this is the lighter
    /// gate the view uses to decide whether to enable the buttons.
    public func canDispatchQuickAction(sessionID: UUID) -> Bool {
        terminals(for: sessionID).contains(where: { $0.isManaged })
    }

    /// Resolves whether a session's task backend declares the
    /// `.projectBoardStatus` capability. Wired by `AppDelegate` using
    /// `ProviderManager.taskBackend(for:)`. CrowCore does not depend on
    /// CrowProvider, so the capability lookup is injected as a closure
    /// (same pattern as `onListWorkspaceRepos`).
    /// Defaults to `nil` so unwired contexts (tests, previews) treat the
    /// capability as absent. See ADR 0005.
    public var canSetProjectStatusResolver: ((Session) -> Bool)?

    /// Whether the session's provider supports setting project-board status,
    /// based on the `TaskBackend` capability set. Replaces the previous
    /// `session.provider == .github` UI guards. See ADR 0005.
    public func canSetProjectStatus(for session: Session) -> Bool {
        canSetProjectStatusResolver?(session) ?? false
    }

    /// Resolves whether a session's code backend declares the `.autoMergeLabel`
    /// capability (i.e. supports adding `crow:merge` to a PR). Wired by
    /// `AppDelegate` using `ProviderManager.codeBackend(for:)`. CrowCore does not
    /// depend on CrowProvider, so the capability lookup is injected as a closure
    /// (same pattern as `canSetProjectStatusResolver`). Defaults to `nil` so
    /// unwired contexts (tests, previews) treat the capability as absent.
    public var canAddMergeLabelResolver: ((Session) -> Bool)?

    /// Whether the session's provider supports adding the `crow:merge` label to
    /// its PR, based on the `CodeBackend` capability set. Without it the merge
    /// setting has no label to mirror.
    public func canAddMergeLabel(for session: Session) -> Bool {
        canAddMergeLabelResolver?(session) ?? false
    }

    public func primaryWorktree(for sessionID: UUID) -> SessionWorktree? {
        worktrees[sessionID]?.first(where: { $0.isPrimary }) ?? worktrees[sessionID]?.first
    }

    /// Whether this session may have its coding agent launched (CROW-1218).
    ///
    /// `.work` sessions (including explore) need at least one registered
    /// worktree with a non-empty branch. PR auto-link matches that branch, so a
    /// git checkout Crow does not know about is not enough. Other kinds skip
    /// this: the Manager has no worktree by design; review and job register a
    /// primary at create.
    public func isReadyToLaunchAgent(_ session: Session) -> Bool {
        guard session.kind == .work else { return true }
        guard let wt = primaryWorktree(for: session.id) else { return false }
        return !wt.branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Ticket Board Helpers

    /// Issues after applying repo exclusion filter.
    public var filteredAssignedIssues: [AssignedIssue] {
        guard !excludeTicketRepos.isEmpty else { return assignedIssues }
        return assignedIssues.filter { !repoMatchesPatterns($0.repo, patterns: excludeTicketRepos) }
    }

    /// Count of issues in a given pipeline status. Treats `.unknown` as `.backlog`.
    public func issueCount(for status: TicketStatus) -> Int {
        filteredAssignedIssues.filter { effectiveStatus($0) == status }.count
    }

    /// Issues filtered by the given pipeline status. Treats `.unknown` as `.backlog`.
    public func issues(for status: TicketStatus) -> [AssignedIssue] {
        filteredAssignedIssues.filter { effectiveStatus($0) == status }
    }

    /// Filtered and sorted issues for the ticket board, applying status filter, search, and sort.
    public var filteredSortedIssues: [AssignedIssue] {
        var result = filteredAssignedIssues

        // Status filter
        if let status = selectedTicketStatus {
            result = result.filter { effectiveStatus($0) == status }
        }

        // Text search
        if !ticketSearchText.isEmpty {
            let query = ticketSearchText.lowercased()
            result = result.filter { issue in
                issue.title.lowercased().contains(query)
                || issue.repo.lowercased().contains(query)
                || "#\(issue.number)".contains(query)
                || issue.labels.contains(where: { $0.name.lowercased().contains(query) })
            }
        }

        // Sort
        result.sort { a, b in
            switch ticketSortOrder {
            case .updatedDesc:
                return (a.updatedAt ?? .distantPast) > (b.updatedAt ?? .distantPast)
            case .updatedAsc:
                return (a.updatedAt ?? .distantPast) < (b.updatedAt ?? .distantPast)
            case .titleAsc:
                return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            case .titleDesc:
                return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedDescending
            case .numberDesc:
                return a.number > b.number
            case .numberAsc:
                return a.number < b.number
            }
        }

        return result
    }

    /// Work sessions eligible to be shown as "linked" on the ticket board: every
    /// non-terminal session (`.active`, `.paused`, `.inReview`), excluding the
    /// terminal `.completed`/`.archived`. Broader than ``activeSessions`` so a
    /// ticket whose session has moved to In Review still shows as linked (#533).
    public var linkableSessions: [Session] {
        sessions.filter { $0.kind == .work && $0.status != .completed && $0.status != .archived }
    }

    /// Whether `session` is the Crow session for `issue`. Exact `ticketURL` match
    /// for all providers, plus a Jira-key fallback (`PROJ-123`) so Jira browse-URL
    /// variants still link (#533). GitHub/GitLab keep exact-URL matching only.
    private func ticketMatches(session: Session, issue: AssignedIssue) -> Bool {
        guard let url = session.effectiveTicketURL(from: links(for: session.id)) else { return false }
        if url == issue.url { return true }
        guard issue.provider == .jira,
              let sessionKey = Validation.jiraKey(from: url),
              let issueKey = Validation.jiraKey(from: issue.url) else { return false }
        return sessionKey.caseInsensitiveCompare(issueKey) == .orderedSame
    }

    /// Find the non-terminal session linked to a given issue. Considers Active,
    /// Paused, and In-Review sessions and matches Jira tickets robustly (#533) —
    /// the board uses this to show the linked-session indicator vs "Start Working".
    public func linkedSession(for issue: AssignedIssue) -> Session? {
        linkableSessions.first { ticketMatches(session: $0, issue: issue) }
    }

    /// Find the assigned issue linked to a given session. Matches exact ticket
    /// URL, plus a Jira-key fallback so labels/metadata resolve for In-Review and
    /// browse-URL-variant Jira sessions (#533).
    public func assignedIssue(for session: Session) -> AssignedIssue? {
        guard session.effectiveTicketURL(from: links(for: session.id)) != nil else { return nil }
        return assignedIssues.first { ticketMatches(session: session, issue: $0) }
    }

    /// ``assignedIssue(for:)`` for many sessions at once, from the state as it
    /// is now. Don't keep it past the main-actor turn that built it.
    public func assignedIssueLookup() -> AssignedIssueLookup { AssignedIssueLookup(appState: self) }

    /// ``linkedSession(for:)`` for many issues at once, from the state as it is
    /// now. Don't keep it past the main-actor turn that built it.
    public func linkedSessionLookup() -> LinkedSessionLookup { LinkedSessionLookup(appState: self) }

    /// The pull request a session PRODUCED, for the `crow_sessions` PR sidecar
    /// (CROW-1115) — the write-side of Corveil's AgentSession PR-outcome scoring
    /// (corveil#2569 sidecar, consumed by corveil#2702). Resolved from the PR Crow
    /// actually opened for the session's branch, so an **issue-linked** session
    /// carries its PR too — not only one whose own ticket is a `/pull/` URL.
    ///
    /// A **review** session PRODUCES nothing: it reviews someone else's PR and
    /// carries a creation-time `.pr` link to *that* PR, so it returns nil rather
    /// than misattributing the reviewed PR to the reviewer. Work and job sessions
    /// author their own branch and are genuine producers.
    ///
    /// Sources, in order:
    /// 1. **Trailer attribution** (`prAttributions`) — authorship ground truth: the
    ///    PR whose branch commits carried this session's `Crow-Session:` trailer.
    ///    Durable (outlives session deletion), independent of the ticket. Only
    ///    populated once the PR's commits have been fetched (auto-merge / auto-rebase).
    /// 2. **The session-scoped `.pr` link** that `PRLinkReconciler` records by
    ///    matching the session's worktree branch to a viewer PR — "the PR Crow opened
    ///    for this branch", with no closing-issue-keyword requirement. This is what
    ///    runs for the common issue-linked session before any trailer fetch.
    ///
    /// The issue's closing-PR hint (`assignedIssue.prURL`) is deliberately NOT used:
    /// it is stamped from *any* OPEN viewer PR that closes the same issue — possibly
    /// a pre-existing or another session's PR — and the upload's write-once 409 makes
    /// a wrong first value uncorrectable, so a missing link yields nil, never a guess.
    public func producedPR(for session: Session) -> (url: String, number: Int)? {
        producedPRLookup(for: [session]).producedPR(for: session)
    }

    /// ``producedPR(for:)`` for many sessions at once, from the state as it is
    /// now. Don't keep it past the main-actor turn that built it.
    public func producedPRLookup(for sessions: [Session]) -> ProducedPRLookup {
        ProducedPRLookup(appState: self, sessions: sessions)
    }

    /// ``producedPR(for:)`` for a caller that has the attributions naming
    /// `session`.
    func producedPR(for session: Session, attributed: [PRSessionAttribution]) -> (url: String, number: Int)? {
        // A reviewer produces nothing; its `.pr` link is the PR under review.
        guard session.kind != .review else { return nil }

        if let best = Self.bestProducedPR(attributed) {
            return (best.prURL, best.prNumber)
        }
        if let prLink = links(for: session.id).first(where: { $0.linkType == .pr }),
           let number = Session.parseReviewPR(url: prLink.url)?.number {
            return (prLink.url, number)
        }
        return nil
    }

    /// Pick the PR to report when a session's trailer appears on more than one
    /// (rare — a session that touched two PRs): a landed PR outranks a still-open
    /// one, and among equals the most recently updated wins.
    nonisolated static func bestProducedPR(_ attributions: [PRSessionAttribution]) -> PRSessionAttribution? {
        attributions.max { a, b in
            let aMerged = a.state == "MERGED"
            let bMerged = b.state == "MERGED"
            if aMerged != bMerged { return bMerged } // a ranks below b only when b merged and a didn't
            return a.updatedAt < b.updatedAt
        }
    }

    /// Find the review request linked to a given session (by matching PR link URL).
    public func reviewRequest(for session: Session) -> ReviewRequest? {
        guard session.kind == .review else { return nil }
        guard let prLink = links(for: session.id).first(where: { $0.linkType == .pr }) else { return nil }
        return reviewRequests.first { $0.url == prLink.url }
    }

    /// Authoritative lookup for "is there already an active review session
    /// for this PR URL?". Cross-references `reviewSessions` (which already
    /// excludes completed/archived) against `links` by `.pr` linkType +
    /// exact URL match. Used by the kickoff watcher, the review-board
    /// buttons, and `SessionService.createReviewSession` as a single source
    /// of truth so they don't rely on the lagging `ReviewRequest.reviewSessionID`
    /// cross-reference that IssueTracker populates one tick late (CROW-406).
    public func existingReviewSession(forPRURL url: String) -> Session? {
        reviewSessions.first { session in
            links(for: session.id).contains { $0.linkType == .pr && $0.url == url }
        }
    }

    /// Labels for a session, sourced from its linked AssignedIssue or ReviewRequest.
    public func labels(forSession session: Session) -> [LabelInfo] {
        labels(forSession: session, issue: assignedIssue(for: session))
    }

    /// ``labels(forSession:)`` for a caller that already has the session's
    /// ``assignedIssue(for:)``.
    public func labels(forSession session: Session, issue: AssignedIssue?) -> [LabelInfo] {
        if let issue {
            return issue.labels
        }
        if let review = reviewRequest(for: session) {
            return review.labels
        }
        return []
    }

    /// Maps `.unknown` project status to `.backlog` for display purposes.
    private func effectiveStatus(_ issue: AssignedIssue) -> TicketStatus {
        issue.projectStatus == .unknown ? .backlog : issue.projectStatus
    }

    public init() {}
}

// MARK: - GitHub Rate Limit

/// Snapshot of the GitHub GraphQL rate-limit state observed from the `rateLimit`
/// block on the last successful query.
public struct GitHubRateLimit: Equatable, Sendable {
    public let remaining: Int
    public let limit: Int
    public let resetAt: Date
    public let cost: Int
    public let observedAt: Date

    public init(remaining: Int, limit: Int, resetAt: Date, cost: Int, observedAt: Date) {
        self.remaining = remaining
        self.limit = limit
        self.resetAt = resetAt
        self.cost = cost
        self.observedAt = observedAt
    }
}

// MARK: - Per-Session Hook State

/// Observable wrapper for per-session agent/hook state.
/// Using a reference-type @Observable class ensures that mutations to one session's
/// state only invalidate views observing THAT session's instance — not all sessions.
@MainActor
@Observable
public final class SessionHookState {
    public var activityState: AgentActivityState = .idle
    public var pendingNotification: HookNotification?
    public var lastToolActivity: ToolActivity?
    public var hookEvents: [HookEvent] = []
    public var analytics: SessionAnalytics?
    /// Completed compactions this app run (ADR 0008 follow-up 3). Persisted at
    /// session end on `SessionAnalyticsSnapshot`, NOT on `PersistedHookState`.
    public var compactionCount: Int = 0
    /// Timestamp of the most recent top-level Stop / StopFailure for this session.
    /// Used to suppress state elevation from background activity (e.g. the
    /// `awaySummaryEnabled` recap subagent in Claude Code ≥ 2.1.108) that
    /// fires after the user's turn has ended. Cleared on the next
    /// UserPromptSubmit, which marks the start of a new real turn.
    public var lastTopLevelStopAt: Date?
    /// The turn that ended at ``lastTopLevelStopAt`` failed (`StopFailure`).
    /// `activityState` can't say so by itself: a background subagent's
    /// permission prompt, once answered, leaves `waiting` behind a turn that
    /// ended well.
    public private(set) var lastTurnFailed: Bool = false
    /// The agent was (re)launched and no hook event has arrived since
    /// (CROW-1475). Set by ``AppState/noteAgentLaunch(sessionID:)`` and by
    /// ``resetForAgentRelaunch()``; cleared by the next hook event. False for
    /// an agent adopted from a surviving tmux window, so a `crowd` restart
    /// doesn't make every running agent look like it's starting.
    public var agentLaunchPending: Bool = false
    /// When ``agentLaunchPending`` was last set.
    public var agentLaunchedAt: Date?
    /// When the first hook event after the latest launch arrived. Drives the
    /// composer settle in ``AgentReadiness``.
    public var agentAnnouncedAt: Date?
    /// When the agent last reported a submitted prompt (`UserPromptSubmit`).
    /// Kept across relaunches: it answers "did my text get through", which a
    /// relaunch doesn't change. In memory only.
    public var lastPromptAt: Date?
    /// When Crow itself typed `/compact` into this agent (CROW-1493,
    /// pre-expiry compaction). The `PostCompact` that follows is Crow's doing,
    /// not a sign the session outgrew its ticket, so it is not counted against
    /// the efficiency grade (ADR 0008). In memory only.
    public var crowCompactionRequestedAt: Date?
    /// The agent stopped at its account's usage limit (CROW-1541). Shown on
    /// the card instead of the hook state, reported as `usage_limit` and the
    /// `usage_limited` agent state, and holds automated prompts until it
    /// resets. In memory only: the monitor reads it back from the transcript
    /// (or pane) on its first pass after a `crowd` restart.
    public var usageLimit: AgentUsageLimit?
    /// An SDK-runtime session's derived status (#1621), as last published:
    /// its `activityState` and `pendingNotification` above are written from
    /// it, and `agent_state`, `doing_now`, `pending_request` and the PR
    /// automation gates read it. Nil for terminal sessions. In memory only:
    /// crowd rebuilds it from the event store at startup.
    public var runtimeStatus: RuntimeSessionStatus?

    public init() {}

    /// Apply what a hook event says about the end of the turn. A failure is
    /// the event that both ends the turn and leaves the agent waiting.
    public func applyTurnEnd(_ transition: AgentStateTransition) {
        switch transition.lastTopLevelStopAt {
        case .leave:
            break
        case .clear:
            lastTopLevelStopAt = nil
            lastTurnFailed = false
        case .set(let date):
            lastTopLevelStopAt = date
            lastTurnFailed = transition.newActivityState == .waiting
        }
    }

    /// How long after Crow sends `/compact` a `PostCompact` is still taken as
    /// its result. A compaction of a very large context takes about a minute;
    /// this leaves room for a slow one without excusing the operator's next.
    public static let crowCompactionWindow: TimeInterval = 15 * 60

    /// True when a `PostCompact` at `date` answers Crow's own `/compact`, and
    /// clears the request so only one compaction is excused per send.
    public func consumeCrowCompactionRequest(at date: Date = Date()) -> Bool {
        guard let requested = crowCompactionRequestedAt else { return false }
        crowCompactionRequestedAt = nil
        let elapsed = date.timeIntervalSince(requested)
        return elapsed >= 0 && elapsed <= Self.crowCompactionWindow
    }

    /// Hook events that mark a prompt the agent accepted (CROW-1475).
    public static let promptSubmitEventName = "UserPromptSubmit"

    /// Record a hook event's effect on launch readiness and `lastPromptAt`.
    /// Called by the `hook-event` handler for every event it attributes to
    /// this session.
    public func noteHookEventForReadiness(_ eventName: String, at date: Date = Date()) {
        if agentLaunchPending {
            agentLaunchPending = false
            agentAnnouncedAt = date
        }
        if eventName == Self.promptSubmitEventName {
            lastPromptAt = date
        }
    }

    /// The hook event that marks a *completed* compaction. `PreCompact` (and
    /// any failed/aborted compaction, which never emits `PostCompact`) is not
    /// graded waste. Named so the `hook-event` handler and this counter agree
    /// on one spelling.
    public static let compactionEventName = "PostCompact"

    /// ADR 0008: count completed compactions only. `PreCompact` (and any
    /// failed/aborted compaction, which never emits `PostCompact`) is not
    /// graded waste.
    public func noteCompactionEvent(_ eventName: String) {
        if eventName == Self.compactionEventName { compactionCount += 1 }
    }

    /// Drop live agent signals so a relaunched pane cannot look "already
    /// announced" from the previous process's SessionStart (CROW-1233).
    /// Analytics / compaction counts stay — those are session-lifetime, not
    /// this TUI instance. Callers: `restartManager`, `recreateTerminalSurface`.
    public func resetForAgentRelaunch() {
        activityState = .idle
        pendingNotification = nil
        lastToolActivity = nil
        hookEvents = []
        lastTopLevelStopAt = nil
        lastTurnFailed = false
        // `usageLimit` stays: the account is still limited after a relaunch
        // (CROW-1541). The usage-limit monitor clears it on a new turn, at
        // the reset time, or when the session leaves Codex.
        // Every caller relaunches the agent right after (CROW-1475).
        agentLaunchPending = true
        agentLaunchedAt = Date()
        agentAnnouncedAt = nil
    }
}

/// Codable, value-type snapshot of the *color-driving* subset of
/// `SessionHookState`, persisted to the store so sidebar status colors are
/// correct immediately on relaunch — before any live hook event arrives (#367).
///
/// Only the fields that drive `SessionListView.statusIndicator` /
/// `rowBackgroundColor` are persisted. `lastToolActivity` is intentionally
/// excluded: it changes on every `PostToolUse` (very high frequency), only
/// feeds the badge text (not colors), and would be stale after relaunch anyway.
public struct PersistedHookState: Codable, Sendable, Equatable {
    public var activityState: AgentActivityState
    public var pendingNotification: HookNotification?
    public var lastTopLevelStopAt: Date?
    /// Nil in a store written before it existed, which reads as not failed.
    public var lastTurnFailed: Bool?

    public init(
        activityState: AgentActivityState = .idle,
        pendingNotification: HookNotification? = nil,
        lastTopLevelStopAt: Date? = nil,
        lastTurnFailed: Bool? = nil
    ) {
        self.activityState = activityState
        self.pendingNotification = pendingNotification
        self.lastTopLevelStopAt = lastTopLevelStopAt
        self.lastTurnFailed = lastTurnFailed
    }
}

@MainActor
extension SessionHookState {
    /// Capture the persistable, color-driving subset of this state.
    public var persistedSnapshot: PersistedHookState {
        PersistedHookState(
            activityState: activityState,
            pendingNotification: pendingNotification,
            lastTopLevelStopAt: lastTopLevelStopAt,
            lastTurnFailed: lastTurnFailed ? true : nil
        )
    }

    /// Seed this state from a persisted snapshot (used on launch).
    public func apply(_ snapshot: PersistedHookState) {
        activityState = snapshot.activityState
        pendingNotification = snapshot.pendingNotification
        lastTopLevelStopAt = snapshot.lastTopLevelStopAt
        lastTurnFailed = snapshot.lastTurnFailed ?? false
    }
}

/// An agent terminal whose agent exited (CROW-1540).
public struct AgentExitMark: Equatable, Sendable {
    /// When Crow first saw the exit.
    public var since: Date
    /// The `agentExited` notification already fired for this exit.
    public var notified: Bool

    public init(since: Date, notified: Bool = false) {
        self.since = since
        self.notified = notified
    }
}
