import Foundation

/// Application configuration stored at `{devRoot}/.claude/config.json`.
///
/// All top-level fields are optional on decode — missing keys fall back to defaults.
/// This means existing config files continue to work when new settings are added
/// (forward compatibility).
public struct AppConfig: Codable, Sendable, Equatable {
    public var workspaces: [WorkspaceInfo]
    public var defaults: ConfigDefaults
    public var notifications: NotificationSettings
    public var sidebar: SidebarSettings
    /// Esc+Tab (or configured binding) session switcher overlay (CROW-976).
    public var switcher: SwitcherSettings
    /// Experimental web Chat view toggle (`crow ui set --chat-view`). Off by default.
    public var chatView: ChatViewSettings
    /// Debug mode (Settings → About, `crow ui set --debug-mode`). Off by
    /// default; gates diagnostic features such as the sidebar recording
    /// indicator. See ``DebugModeSettings``.
    public var debugMode: DebugModeSettings
    public var remoteControlEnabled: Bool
    public var managerAutoPermissionMode: Bool
    /// When true, sessions launched by the Jobs scheduler start with
    /// `--permission-mode auto` so their prompts can run `crow`, `gh`, and
    /// `git` without per-call approval. Defaults to true — jobs are
    /// unattended by definition. Claude Code 2.1.257–2.1.338 could stall once
    /// on the first extra-workdir Read (CROW-1176; removed in 2.1.339, #1673);
    /// Crow does not bypass that kind of prompt.
    /// `--permission-prompts none` is print-mode only and is not emitted (CROW-1215).
    public var jobsAutoPermissionMode: Bool
    /// When true, code-review sessions start with `--permission-mode auto` so
    /// the review prompt can run `crow`, `gh`, and `git` without per-call
    /// approval. Defaults to true — reviews kick off unattended, like jobs.
    /// Same extra-workdir Read residual as jobs on 2.1.257–2.1.338 (CROW-1176);
    /// review clones under `{devRoot}/crow-reviews/` were the likely first hit.
    /// `--permission-prompts none` is print-mode only and is not emitted (CROW-1215).
    public var reviewAutoPermissionMode: Bool
    /// When true, newly launched work coder views start with
    /// `--permission-mode auto` (auto-accept) instead of the default plan
    /// mode. Applies to `.work` sessions only — Manager and jobs have their
    /// own toggles. Defaults to false so existing behavior is preserved
    /// unless the user opts in (#586).
    public var coderViewAutoPermissionMode: Bool
    public var telemetry: TelemetryConfig
    /// Terminal wheel-scroll tuning (CROW-835). Separate knobs for the two
    /// per-surface scroll paths (ADR-0013): local scrollback lines-per-notch on
    /// plain shells, and forwarded notches-per-notch on agent surfaces.
    public var terminal: TerminalSettings
    public var autoRespond: AutoRespondSettings
    /// Context-size threshold and the opt-in pre-expiry `/compact`
    /// (CROW-1493). See ``ContextCompactionSettings``.
    public var contextCompaction: ContextCompactionSettings
    /// When true, `setup.sh` writes a per-worktree `.claude/settings.local.json`
    /// that overrides Claude Code's `attribution.commit` to include the crow
    /// session UUID alongside the standard `Co-Authored-By: Claude` trailer.
    public var attributionTrailers: Bool
    /// When true, `crow attribution` adds the session's model id to Crow
    /// footers (`… via Claude Code · claude-opus-5-5`). Defaults to true; set
    /// false to keep the harness-only footer (CROW-1533).
    public var attributionModel: Bool
    /// When true, the IssueTracker watches for PRs labeled `crow:merge`
    /// and enables GitHub native auto-merge (squash) — but only on PRs
    /// authored by Crow (Crow-Session trailer matching a known session).
    /// Opt-in: defaults to false (CROW-299).
    public var autoMergeWatcherEnabled: Bool
    /// When true, the IssueTracker dispatches `/crow-workspace` to the
    /// Manager terminal for assigned open issues labeled `crow:auto`, or
    /// `/crow-workspace --explore` for `crow:explore` (CROW-1149). Opt-in:
    /// defaults to false (CROW-312). Trigger labels are stripped after a
    /// successful dispatch so the claim remains one-shot per issue. While
    /// disabled, labels are left alone so a later opt-in can still pick
    /// up previously-labeled issues. `crow:auto` wins when both are present.
    public var autoCreateWatcherEnabled: Bool
    /// When true, the daemon adds `crow:reviewing` to a PR when a Crow review
    /// session starts and removes it when that review ends (CROW-1310).
    /// Opt-in: defaults to false. A reviewer without permission to label the
    /// repo gets no label; the review still starts. Identity is the latest
    /// `LabeledEvent` actor, not a per-user label.
    public var reviewInProgressLabelEnabled: Bool
    /// Auto kick-off for the backlog brief (#1608): whether a brief round may
    /// label `crow:auto` on tickets that pass its litmus, and how many in any
    /// 24 hours. Off by default. See ``AutoKickoffSettings``.
    public var autoKickoff: AutoKickoffSettings
    public var cleanup: CleanupConfig
    /// Periodic check against `corveil/crow` `main` to surface when this build
    /// is behind upstream (CROW-938). Off-able; interval floored at 1h.
    public var versionUpdate: VersionUpdateConfig
    /// Scheduled jobs: named sets of prompts that fire automatically on a
    /// schedule, scoped to a repo. Driven by `JobScheduler` (CROW-317).
    public var jobs: [JobConfig]
    /// Where shared jobs live (CROW-1607, ADR 0036): a repo both operators push
    /// to. `nil` means this machine takes no part in shared jobs. Shared job
    /// definitions are never copied into `jobs`; they live in the repo's
    /// `refs/crow/jobs` and are read through `SharedJobsService`.
    public var sharedJobs: SharedJobsSettings?
    /// The agent used for newly created sessions when none is specified.
    /// Existing persisted configs without this key decode to `.claudeCode`.
    public var defaultAgentKind: AgentKind
    /// Per-action-type overrides. When a key is present, sessions of that
    /// kind are created with the mapped agent; when absent, they fall back
    /// to `defaultAgentKind`. Honored for every `SessionKind`, including
    /// `.manager` (CROW-433 — Manager was previously pinned to Claude Code).
    ///
    /// Keyed by `SessionKind.rawValue` (string) rather than `SessionKind`
    /// directly so JSON serializes as an object literal like
    /// `{"review": "codex"}` — Swift's default `JSONEncoder` only treats
    /// dictionaries with `String`/`Int` keys as JSON objects.
    public var agentsByKind: [String: AgentKind]
    /// The SDK runtime flag (#1614): a global opt-in, then the runtime new
    /// sessions of each kind get while it is on. Off by default, and nothing
    /// launches on the SDK while it is off. Read by `crow agents list`, written
    /// by `crow agents set --sdk-runtime/--work-runtime`. See
    /// ``SDKRuntimeSettings``.
    public var sdkRuntime: SDKRuntimeSettings
    /// The CI queue controller (crow#1787, experimental): serialize the
    /// label-gated `ci:full` suite across session PRs, one holder per repo,
    /// with no agent in the loop. Off by default. Read by `crow ci-queue
    /// status`, written by `crow ci-queue set --enabled`. See
    /// ``CIQueueSettings``.
    public var ciQueue: CIQueueSettings
    /// Deterministic dispatch (crow#1802, experimental): URL dispatches run
    /// `crowd`'s `start-work` instead of typing `/crow-workspace` into the
    /// primary Manager. Off by default. Read by `crow automation get`, written
    /// by `crow automation set --deterministic-dispatch`. See
    /// ``DeterministicDispatchSettings``.
    public var deterministicDispatch: DeterministicDispatchSettings
    /// Values the `threads.*` trial flags' behaviors read beside the flag
    /// (crow#1833): `threads.children.autoAdopt`, which spawns a child for a
    /// second PR without asking. Read by `crow automation get`, written by
    /// `crow automation set --children-auto-adopt`. See ``ThreadsSettings``.
    public var threads: ThreadsSettings
    /// Trial flags' state (crow#1810), keyed by flag key: on, when the trial
    /// started and expires, and its keep-or-kill verdict. The flags themselves
    /// are defined in code (``ExperimentRegistry``); read them only through
    /// ``ExperimentFlags/isOn(_:session:in:)``. Written by `crow flag
    /// on|off|verdict` and Settings → Experimental → Trials, never by a
    /// `set-config` save, which keeps the stored block. Empty means every flag
    /// is off.
    public var experiments: [String: ExperimentState]
    /// Optional AI gateway for the Manager session's `claude` launch. The
    /// Manager sits at `devRoot` and isn't bound to a single workspace, so it
    /// has its own gateway rather than inheriting any one workspace's. When nil,
    /// the Manager uses the vanilla Anthropic API (env vars explicitly unset so a
    /// global `~/.zshrc` export doesn't bleed in). Per-workspace `gateway` blocks
    /// apply to non-Manager sessions only (CROW-402).
    public var managerGateway: WorkspaceGateway?
    /// Optional Jira REST credential, shared org-wide (one Jira account), used
    /// only by the in-app status fetch (the #523 workspace status-map dropdown).
    /// Claude Code sessions get Jira via the global `jira` MCP in `~/.claude.json`,
    /// so Crow no longer injects any MCP (CROW-528). The API token is stored as an
    /// `op://` reference (resolved on demand) so it never lands at rest in
    /// `config.json`. When nil, the "Fetch from Jira" status button is disabled.
    public var jiraCredential: JiraCredential?

    /// Optional web-access password (CROW-593). When set, non-local access to the
    /// daemon's HTTP/WS surface requires logging in with this password; loopback
    /// (localhost) access stays unauthenticated. Stored as a PBKDF2 hash + salt so
    /// the plaintext never lands in `config.json`, and stripped from the config
    /// sent to clients (they only learn that a password is set). Set/cleared via
    /// the `set-web-password` RPC, never through `set-config`.
    public var webAuth: WebAuthConfig?

    /// Scoped bearer tokens for the read-only MCP server at `POST /mcp` (CROW-1004).
    /// Each record stores a SHA-256 hash of the token, never the token itself — the
    /// plaintext is returned exactly once, by `mcp-token-mint`. Stripped of its hash
    /// before the config reaches a browser and restored verbatim on the way back
    /// (`SettingsSecrets`), so a `set-config` round-trip can neither mint nor revoke
    /// one. Minted/revoked via the local-only `mcp-token-*` RPCs.
    public var mcpTokens: [MCPTokenRecord]

    /// OAuth grants issued to MCP clients through `/oauth/authorize` (CROW-1465) —
    /// the third credential path, used by Claude's connectors (web, Desktop,
    /// mobile). Each grant holds a SHA-256 hash of its current refresh token; its
    /// short-lived access tokens are ordinary `mcpTokens` records carrying the
    /// grant's id. Created only by the consent page (which requires the web
    /// password), revoked via `mcp-token-revoke`, and stripped / restored by
    /// `SettingsSecrets` exactly like `mcpTokens`.
    public var mcpOAuthGrants: [MCPOAuthGrant]

    /// Session-log collector behavior tuning (CROW-1056; slimmed in CROW-1070).
    /// Holds only the three global knobs — ledger retention, quiet period, upload
    /// cap. The opt-in and the upload destination + credential are per-workspace
    /// (the `uploadSessionLogs` checkbox reusing that workspace's local-only
    /// `gateway`), so this block carries no secret and is an ordinary
    /// browser-editable config block. `nil`/absent means all-default knobs.
    public var logSync: LogSyncConfig?

    /// First-class Corveil integration connection state (CROW-1118; epic
    /// CROW-1117). The source of truth for Crow's Corveil "Connect" (OAuth)
    /// integration — base URL, self-registered client id, connected user, per-org
    /// key metadata, and the OAuth tokens. The existing `WorkspaceGateway` +
    /// logsync configs are *generated* from it. Absent (`nil`) means "not
    /// connected". Its three OAuth token strings are secrets: `SettingsSecrets`
    /// blanks them for the browser and restores the whole block on the way back,
    /// so they never leave via `get-config`/`set-config` and a round-trip can't
    /// clear the connection. See ``CorveilConnection``.
    public var corveilConnection: CorveilConnection?

    /// The web UI skin a browser uses until it picks its own (CROW-1334). A skin
    /// id, built in or custom; `nil`/absent means Corveil. A per-browser choice
    /// in Settings → General still wins. Written by `crow skin default`.
    public var webDefaultSkin: String?

    /// The address Crow is reached at from off this machine (CROW-1705): an
    /// `https` origin with no path, such as `https://crow.example.ts.net`, typed
    /// once by the operator. `crow mcp connect` and Settings → Web access build
    /// the remote MCP URLs from it. Crow never detects a proxy itself, so this is
    /// the first source; the last origin seen through a trusted proxy and a
    /// placeholder follow (``MCPConnectInfo``). Not a secret. Validated by
    /// ``PublicURL/normalize(_:)`` on every write: `crow mcp public-url set`,
    /// the `mcp-public-url-set` RPC and `set-config`.
    public var publicURL: String?

    /// Effective review-exclude patterns: the global `defaults.excludeReviewRepos`
    /// unioned with every workspace's per-workspace `excludeReviewRepos`. A repo
    /// excluded by any workspace (or the global default) is hidden from the review
    /// board. Order is irrelevant — `repoMatchesPatterns` matches on any pattern.
    public var effectiveExcludeReviewRepos: [String] {
        defaults.excludeReviewRepos + workspaces.flatMap(\.excludeReviewRepos)
    }

    /// Whether a PR whose **base** repo is `repoSlug` (`owner/repo`) may be
    /// merged by Crow's direct-merge fallback without a review (CROW-1763): any
    /// workspace's ``WorkspaceInfo/mergeWithoutReviewRepos`` matches it. Same
    /// union-across-workspaces rule and ``repoMatchesPatterns`` glob semantics
    /// as `autoReviewRepos`. An empty slug never matches.
    public func mergesWithoutReview(repoSlug: String) -> Bool {
        guard !repoSlug.isEmpty else { return false }
        return repoMatchesPatterns(repoSlug, patterns: workspaces.flatMap(\.mergeWithoutReviewRepos))
    }

    /// Whether a review of a PR whose **base** repo is `repoSlug` may post its
    /// verdict as a self-review (CROW-1766): any workspace's
    /// ``WorkspaceInfo/selfReviewRepos`` matches it. Same union-across-workspaces
    /// rule and ``repoMatchesPatterns`` glob semantics as `autoReviewRepos`. An
    /// empty slug never matches. Whether the `gh` viewer wrote the PR is the
    /// other half of the gate, checked by `ReviewBodyPost`.
    public func selfReviews(repoSlug: String) -> Bool {
        ReviewBodyPost.selfReviewOptedIn(
            repoSlug: repoSlug, patterns: workspaces.flatMap(\.selfReviewRepos))
    }

    /// Whether Crow holds a `crow:merge` PR whose **base** repo is `repoSlug`
    /// on the merge gate itself, whatever GitHub's `autoMergeAllowed` says
    /// (crow#1896): a workspace with ``WorkspaceInfo/holdMergeForSelfReview``
    /// on lists the repo in its own ``WorkspaceInfo/selfReviewRepos``.
    public func holdsMergeForSelfReview(repoSlug: String) -> Bool {
        ReviewBodyPost.selfReviewOptedIn(
            repoSlug: repoSlug,
            patterns: workspaces.filter(\.holdMergeForSelfReview).flatMap(\.selfReviewRepos))
    }

    /// Whether a ticketless session working in one of these repos defaults to
    /// full-send (crow#1817).
    ///
    /// The session's own workspace decides. `workspaceNames` are the folders
    /// its worktrees sit in (`{devRoot}/{workspace}/{dir}`); when one names a
    /// configured workspace, only that workspace's ``WorkspaceInfo/fullSendRepos``
    /// count, so one workspace's list never makes another workspace's session
    /// full-send. `repoSlugs` (the session's PR repos) match with
    /// ``repoMatchesPatterns``. `repoNames` (bare worktree repo names, for a
    /// session with no PR yet) match a pattern whose repo half is that name
    /// exactly (`acme/tools` matches `tools`); globs never match a bare name.
    ///
    /// A session whose workspace isn't known (no worktree in a configured
    /// workspace's folder) matches its PR slugs against every workspace's
    /// list, as the merge-without-review and self-review lists do, and never
    /// a bare name: nothing then says whose `tools` it is.
    public func defaultsToFullSend(
        repoSlugs: [String], repoNames: [String] = [], workspaceNames: [String] = []
    ) -> Bool {
        let wanted = Set(workspaceNames.map { $0.lowercased() })
        let own = workspaces.filter { wanted.contains($0.name.lowercased()) }
        let patterns = (own.isEmpty ? workspaces : own).flatMap(\.fullSendRepos)
        guard !patterns.isEmpty else { return false }
        if repoSlugs.contains(where: { !$0.isEmpty && repoMatchesPatterns($0, patterns: patterns) }) {
            return true
        }
        let names = Set(repoNames.map { $0.lowercased() }.filter { !$0.isEmpty })
        guard !own.isEmpty, !names.isEmpty else { return false }
        return patterns.contains { pattern in
            guard !pattern.contains("*"), let name = pattern.split(separator: "/").last else { return false }
            return names.contains(name.lowercased())
        }
    }

    /// The PR update strategy for a session in the workspace named `name`
    /// (CROW-1544): that workspace's ``WorkspaceInfo/prUpdateStrategy`` when it
    /// sets one, else the global ``AutoRespondSettings/prUpdateStrategy``.
    /// Matched case-insensitively, like every other workspace-name lookup (APFS
    /// folders can differ in case from the configured name). `nil`, or a name no
    /// workspace has, gets the global value.
    public func prUpdateStrategy(forWorkspaceNamed name: String?) -> PRUpdateStrategy {
        if let name,
           let workspace = workspaces.first(where: { $0.name.lowercased() == name.lowercased() }),
           let override = workspace.prUpdateStrategy {
            return override
        }
        return autoRespond.prUpdateStrategy
    }

    /// The workspace that owns a repo, addressed by its `owner/repo` slug.
    ///
    /// Membership is `alwaysInclude` ∪ `autoReviewRepos` — the two lists that name
    /// repos a workspace *works on*. `excludeReviewRepos` is deliberately **not**
    /// subtracted: it's a review-board *visibility* filter, not a membership
    /// statement, so a repo hidden from the board still belongs to the workspace
    /// and still gets its gateway (CROW-891).
    ///
    /// Patterns use ``repoMatchesPatterns`` glob semantics — case-insensitive, one
    /// `*`. Ambiguity resolves deterministically so two workspaces claiming the
    /// same repo can't flip the answer between launches: a workspace naming the
    /// slug **exactly** beats one matching only through a glob, and among equals
    /// the earlier entry in `workspaces` (config file order) wins.
    ///
    /// Returns nil when no workspace claims the slug. Callers must treat that as
    /// "unset", not "inherit" — see `SessionService.workspaceGatewayResolved`.
    public func workspace(forRepoSlug slug: String) -> WorkspaceInfo? {
        let lowerSlug = slug.lowercased()
        var globMatch: WorkspaceInfo?
        for workspace in workspaces {
            let patterns = workspace.alwaysInclude + workspace.autoReviewRepos
            guard repoMatchesPatterns(slug, patterns: patterns) else { continue }
            if patterns.contains(where: { $0.lowercased() == lowerSlug }) {
                return workspace  // exact beats glob; first exact in config order wins
            }
            if globMatch == nil { globMatch = workspace }
        }
        return globMatch
    }

    /// The review round budget for a PR in `slug` (crow#1885): that of the
    /// workspace that claims the repo (``workspace(forRepoSlug:)``). Nil, no
    /// budget, when that workspace has it off or no workspace claims the repo
    /// (crow#1894).
    public func reviewRoundBudget(forRepoSlug slug: String) -> Int? {
        workspace(forRepoSlug: slug)?.effectiveReviewRoundBudget
    }

    public init(
        workspaces: [WorkspaceInfo] = [],
        defaults: ConfigDefaults = ConfigDefaults(),
        notifications: NotificationSettings = NotificationSettings(),
        sidebar: SidebarSettings = SidebarSettings(),
        switcher: SwitcherSettings = SwitcherSettings(),
        chatView: ChatViewSettings = ChatViewSettings(),
        debugMode: DebugModeSettings = DebugModeSettings(),
        remoteControlEnabled: Bool = false,
        managerAutoPermissionMode: Bool = true,
        jobsAutoPermissionMode: Bool = true,
        reviewAutoPermissionMode: Bool = true,
        coderViewAutoPermissionMode: Bool = false,
        telemetry: TelemetryConfig = TelemetryConfig(),
        terminal: TerminalSettings = TerminalSettings(),
        autoRespond: AutoRespondSettings = AutoRespondSettings(),
        contextCompaction: ContextCompactionSettings = ContextCompactionSettings(),
        attributionTrailers: Bool = true,
        attributionModel: Bool = true,
        autoMergeWatcherEnabled: Bool = false,
        autoCreateWatcherEnabled: Bool = false,
        reviewInProgressLabelEnabled: Bool = false,
        autoKickoff: AutoKickoffSettings = AutoKickoffSettings(),
        cleanup: CleanupConfig = CleanupConfig(),
        versionUpdate: VersionUpdateConfig = VersionUpdateConfig(),
        jobs: [JobConfig] = [],
        sharedJobs: SharedJobsSettings? = nil,
        defaultAgentKind: AgentKind = .claudeCode,
        agentsByKind: [String: AgentKind] = [:],
        sdkRuntime: SDKRuntimeSettings = SDKRuntimeSettings(),
        ciQueue: CIQueueSettings = CIQueueSettings(),
        deterministicDispatch: DeterministicDispatchSettings = DeterministicDispatchSettings(),
        threads: ThreadsSettings = ThreadsSettings(),
        experiments: [String: ExperimentState] = [:],
        managerGateway: WorkspaceGateway? = nil,
        jiraCredential: JiraCredential? = nil,
        webAuth: WebAuthConfig? = nil,
        mcpTokens: [MCPTokenRecord] = [],
        mcpOAuthGrants: [MCPOAuthGrant] = [],
        logSync: LogSyncConfig? = nil,
        corveilConnection: CorveilConnection? = nil,
        webDefaultSkin: String? = nil,
        publicURL: String? = nil
    ) {
        self.workspaces = workspaces
        self.defaults = defaults
        self.notifications = notifications
        self.sidebar = sidebar
        self.switcher = switcher
        self.chatView = chatView
        self.debugMode = debugMode
        self.remoteControlEnabled = remoteControlEnabled
        self.managerAutoPermissionMode = managerAutoPermissionMode
        self.jobsAutoPermissionMode = jobsAutoPermissionMode
        self.reviewAutoPermissionMode = reviewAutoPermissionMode
        self.coderViewAutoPermissionMode = coderViewAutoPermissionMode
        self.telemetry = telemetry
        self.terminal = terminal
        self.autoRespond = autoRespond
        self.contextCompaction = contextCompaction
        self.attributionTrailers = attributionTrailers
        self.attributionModel = attributionModel
        self.autoMergeWatcherEnabled = autoMergeWatcherEnabled
        self.autoCreateWatcherEnabled = autoCreateWatcherEnabled
        self.reviewInProgressLabelEnabled = reviewInProgressLabelEnabled
        self.autoKickoff = autoKickoff
        self.cleanup = cleanup
        self.versionUpdate = versionUpdate
        self.jobs = jobs
        self.sharedJobs = sharedJobs
        self.defaultAgentKind = defaultAgentKind
        self.agentsByKind = agentsByKind
        self.sdkRuntime = sdkRuntime
        self.ciQueue = ciQueue
        self.deterministicDispatch = deterministicDispatch
        self.threads = threads
        self.experiments = experiments
        self.managerGateway = managerGateway
        self.jiraCredential = jiraCredential
        self.webAuth = webAuth
        self.mcpTokens = mcpTokens
        self.mcpOAuthGrants = mcpOAuthGrants
        self.logSync = logSync
        self.corveilConnection = corveilConnection
        self.webDefaultSkin = webDefaultSkin
        self.publicURL = publicURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaces = try container.decodeIfPresent([WorkspaceInfo].self, forKey: .workspaces) ?? []
        defaults = try container.decodeIfPresent(ConfigDefaults.self, forKey: .defaults) ?? ConfigDefaults()
        notifications = try container.decodeIfPresent(NotificationSettings.self, forKey: .notifications) ?? NotificationSettings()
        sidebar = try container.decodeIfPresent(SidebarSettings.self, forKey: .sidebar) ?? SidebarSettings()
        switcher = try container.decodeIfPresent(SwitcherSettings.self, forKey: .switcher) ?? SwitcherSettings()
        chatView = try container.decodeIfPresent(ChatViewSettings.self, forKey: .chatView) ?? ChatViewSettings()
        debugMode = try container.decodeIfPresent(DebugModeSettings.self, forKey: .debugMode) ?? DebugModeSettings()
        remoteControlEnabled = try container.decodeIfPresent(Bool.self, forKey: .remoteControlEnabled) ?? false
        managerAutoPermissionMode = try container.decodeIfPresent(Bool.self, forKey: .managerAutoPermissionMode) ?? true
        jobsAutoPermissionMode = try container.decodeIfPresent(Bool.self, forKey: .jobsAutoPermissionMode) ?? true
        reviewAutoPermissionMode = try container.decodeIfPresent(Bool.self, forKey: .reviewAutoPermissionMode) ?? true
        coderViewAutoPermissionMode = try container.decodeIfPresent(Bool.self, forKey: .coderViewAutoPermissionMode) ?? false
        telemetry = try container.decodeIfPresent(TelemetryConfig.self, forKey: .telemetry) ?? TelemetryConfig()
        terminal = try container.decodeIfPresent(TerminalSettings.self, forKey: .terminal) ?? TerminalSettings()
        autoRespond = try container.decodeIfPresent(AutoRespondSettings.self, forKey: .autoRespond) ?? AutoRespondSettings()
        contextCompaction = try container.decodeIfPresent(
            ContextCompactionSettings.self, forKey: .contextCompaction) ?? ContextCompactionSettings()
        attributionTrailers = try container.decodeIfPresent(Bool.self, forKey: .attributionTrailers) ?? true
        attributionModel = try container.decodeIfPresent(Bool.self, forKey: .attributionModel) ?? true
        autoMergeWatcherEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoMergeWatcherEnabled) ?? false
        autoCreateWatcherEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoCreateWatcherEnabled) ?? false
        reviewInProgressLabelEnabled = try container.decodeIfPresent(Bool.self, forKey: .reviewInProgressLabelEnabled) ?? false
        // `try?`: a wrong-typed block (`"autoKickoff": true`) reads as off
        // rather than failing the whole config.
        autoKickoff = (try? container.decodeIfPresent(AutoKickoffSettings.self, forKey: .autoKickoff))
            ?? AutoKickoffSettings()
        // Backward-compat (CROW-551): the pre-CROW-551 top-level
        // `autoRebaseWatcherEnabled` moved into
        // `autoRespond.autoRebaseAndResolveConflicts`. Carry an existing opt-in
        // forward; the legacy key stays out of `CodingKeys`, so the next encode
        // drops it and a later opt-out sticks.
        let rebaseLegacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
        if try rebaseLegacyContainer.decodeIfPresent(Bool.self, forKey: .autoRebaseWatcherEnabled) == true {
            autoRespond.autoRebaseAndResolveConflicts = true
        }
        cleanup = try container.decodeIfPresent(CleanupConfig.self, forKey: .cleanup) ?? CleanupConfig()
        versionUpdate = try container.decodeIfPresent(VersionUpdateConfig.self, forKey: .versionUpdate)
            ?? VersionUpdateConfig()
        jobs = try container.decodeIfPresent([JobConfig].self, forKey: .jobs) ?? []
        sharedJobs = try container.decodeIfPresent(SharedJobsSettings.self, forKey: .sharedJobs)
        defaultAgentKind = try container.decodeIfPresent(AgentKind.self, forKey: .defaultAgentKind) ?? .claudeCode
        agentsByKind = try container.decodeIfPresent([String: AgentKind].self, forKey: .agentsByKind) ?? [:]
        // `try?`: even a wrong-typed block (`"sdkRuntime": true`) must not fail
        // the whole config. `SDKRuntimeSettings` tolerates bad contents itself.
        sdkRuntime = (try? container.decodeIfPresent(SDKRuntimeSettings.self, forKey: .sdkRuntime))
            ?? SDKRuntimeSettings()
        // Same tolerance: a bad block reads as "off", never a failed config.
        ciQueue = (try? container.decodeIfPresent(CIQueueSettings.self, forKey: .ciQueue))
            ?? CIQueueSettings()
        deterministicDispatch = (try? container.decodeIfPresent(
            DeterministicDispatchSettings.self, forKey: .deterministicDispatch))
            ?? DeterministicDispatchSettings()
        threads = (try? container.decodeIfPresent(ThreadsSettings.self, forKey: .threads)) ?? ThreadsSettings()
        // A malformed block reads as "every flag off", never a failed config.
        experiments = ExperimentState.decodeMap(from: container, forKey: .experiments)
        managerGateway = try container.decodeIfPresent(WorkspaceGateway.self, forKey: .managerGateway)
        if let cred = try container.decodeIfPresent(JiraCredential.self, forKey: .jiraCredential) {
            jiraCredential = cred
        } else {
            // Backward-compat: migrate the pre-CROW-528 `atlassianMCP` block
            // (email/tokenRef) into the new Jira REST credential. Decoded from a
            // separate container so the legacy key stays out of `CodingKeys`
            // (which also drives the synthesized `encode(to:)`).
            let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
            if let legacy = try legacyContainer.decodeIfPresent(LegacyAtlassianMCP.self, forKey: .atlassianMCP),
               !legacy.email.isEmpty || !legacy.tokenRef.isEmpty {
                jiraCredential = JiraCredential(username: legacy.email, tokenRef: legacy.tokenRef)
            } else {
                jiraCredential = nil
            }
        }
        webAuth = try container.decodeIfPresent(WebAuthConfig.self, forKey: .webAuth)
        mcpTokens = try container.decodeIfPresent([MCPTokenRecord].self, forKey: .mcpTokens) ?? []
        mcpOAuthGrants = try container.decodeIfPresent([MCPOAuthGrant].self, forKey: .mcpOAuthGrants) ?? []
        logSync = try container.decodeIfPresent(LogSyncConfig.self, forKey: .logSync)
        corveilConnection = try container.decodeIfPresent(CorveilConnection.self, forKey: .corveilConnection)
        webDefaultSkin = try container.decodeIfPresent(String.self, forKey: .webDefaultSkin)
        publicURL = try container.decodeIfPresent(String.self, forKey: .publicURL)
    }

    /// Pre-CROW-528 shape of the now-removed `atlassianMCP` config, decoded only
    /// to migrate an existing `config.json` forward to `jiraCredential`.
    private struct LegacyAtlassianMCP: Decodable {
        var email: String = ""
        var tokenRef: String = ""
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
            tokenRef = try c.decodeIfPresent(String.self, forKey: .tokenRef) ?? ""
        }
        enum CodingKeys: String, CodingKey { case email, tokenRef }
    }

    /// Decode-only keys for legacy/migrated fields that no longer have a stored
    /// property (so they must stay out of `CodingKeys`, which drives encoding).
    private enum LegacyCodingKeys: String, CodingKey {
        case atlassianMCP
        case autoRebaseWatcherEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case workspaces, defaults, notifications, sidebar, switcher, chatView, debugMode, remoteControlEnabled, managerAutoPermissionMode, jobsAutoPermissionMode, reviewAutoPermissionMode, coderViewAutoPermissionMode, telemetry, terminal, autoRespond, contextCompaction, attributionTrailers, attributionModel, autoMergeWatcherEnabled, autoCreateWatcherEnabled, reviewInProgressLabelEnabled, autoKickoff, cleanup, versionUpdate, jobs, sharedJobs, defaultAgentKind, agentsByKind, sdkRuntime, ciQueue, deterministicDispatch, threads, experiments, managerGateway, jiraCredential, webAuth, mcpTokens, mcpOAuthGrants, logSync, corveilConnection, webDefaultSkin, publicURL
    }

    /// Resolve the agent that should drive a newly-created session of the
    /// given kind. Prefers an explicit `agentsByKind` override, falling
    /// back to `defaultAgentKind` (CROW-421, CROW-433).
    public func agentKind(for sessionKind: SessionKind) -> AgentKind {
        return agentsByKind[sessionKind.rawValue] ?? defaultAgentKind
    }
}

extension AppConfig {
    /// Propagate a Corveil org key rotation across every stored gateway that embeds
    /// the old key value — the Manager gateway and each workspace gateway
    /// (corveil/crow#1124). The rotation itself lives in the connection's
    /// `orgKeySecrets`; this carries the new value into the gateways derived from it
    /// so neither the AI-gateway launch nor the reused log-upload credential is left
    /// authenticating with the revoked key.
    ///
    /// A no-op when `oldSecret` is blank or unchanged (see
    /// ``WorkspaceGateway/rewritingGatewayKey(from:to:)``), so it is safe to call on
    /// a first mint (no prior secret) as well as a rotate.
    public mutating func propagateCorveilKeyRotation(from oldSecret: String, to newSecret: String) {
        guard !oldSecret.isEmpty, oldSecret != newSecret else { return }
        managerGateway = managerGateway?.rewritingGatewayKey(from: oldSecret, to: newSecret)
        for index in workspaces.indices {
            workspaces[index].gateway =
                workspaces[index].gateway?.rewritingGatewayKey(from: oldSecret, to: newSecret)
        }
    }
}
