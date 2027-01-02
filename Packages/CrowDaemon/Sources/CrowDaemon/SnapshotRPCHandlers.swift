import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Live snapshot, scorecard, whole-blob config, and first-run setup.
///
/// Extracted from `makeCommandRouter`'s dictionary literal (CROW-1134).
func makeSnapshotHandlers(
    appState: AppState,
    store: JSONStore,
    rebuildScorecard: (@MainActor @Sendable () async -> Void)?,
    devRoot: String,
    ciQueue: CIQueueController? = nil,
    mergeTrain: MergeTrain? = nil,
    tracker: IssueTracker? = nil
) -> [String: CommandRouter.Handler] {
    // The explicit annotation is load-bearing, not decoration: a large
    // dictionary of closures without a contextual type blows Swift's
    // type-checker solver budget (CROW-1134).
    let handlers: [String: CommandRouter.Handler] = [
        // Batched live per-session state (remote-control + PR + PR link).
        // Forwarded to the app when running; with the app down the daemon builds
        // the same map from its OWN appState — prStatus from the board poll, RC
        // flags from the runtime terminal set, and the (possibly memory-only) PR
        // link from `links(for:)`. Matches the app's makeEngineRouter shape so the
        // web shows PR badges wherever the desktop does (CROW-581, M-E).
        //
        // Copy on MainActor, encode off it (CROW-1180). The web polls this every
        // 4s; JSONValue / analytics DTO encoding used to sit inside the same
        // `MainActor.run` and pin the actor that every Unix-socket CLI RPC
        // shares. Same snapshot pattern as `get-state` and
        // `LaunchScaffold.repairStaleHooks` (#892): concurrent applies still
        // serialize on the actor; encoding an immutable copy cannot tear AppState.
        // Memory only — do not await GitHub or other I/O here.
        "list-sessions-live": { _ in
            let config = ConfigStore.loadConfig(devRoot: devRoot)
            let snapshots = await MainActor.run {
                snapshotLiveSessions(
                    from: appState, stored: store.data, trainRepos: Set(mergeTrain?.actingRepos ?? []),
                    ciFull: CIFullChipSource(
                        appState: appState, config: config, queue: ciQueue, train: mergeTrain),
                    tracker: tracker)
            }
            return encodeLiveSessions(snapshots)
        },

        // Full render-state snapshot so a rich client (the macOS app) can rebuild
        // its entire AppState in ONE call, then keep it fresh by re-fetching on
        // each EventHub `changed` push. Read-only and always local — the daemon's
        // own AppState is the live view whether or not the desktop app is up, and
        // there is nothing to forward (ADR 0007; CROW-581, Stage 2 / F). The
        // response object *is* a `DaemonStateSnapshot` — the client decodes the
        // whole result into that type.
        "get-state": { _ in
            let snapshot = await MainActor.run { () -> DaemonStateSnapshot in
                // Strip credentials (Jira token, gateway auth headers, web-password
                // hash+salt) before sending state to any authenticated /rpc client —
                // the same treatment get-config applies. Without this, get-state
                // shipped the raw AppConfig secrets over the wire (review: Red 1).
                let safeConfig = ConfigStore.loadConfig(devRoot: devRoot)
                    .map(SettingsSecrets.strippedForTransport)
                return DaemonStateSnapshot(appState: appState, config: safeConfig)
            }
            do {
                guard case .object(let dict) = try JSONValue(encoding: snapshot) else {
                    throw DaemonRPCError.applicationError("state snapshot did not encode to an object")
                }
                return dict
            } catch let error as DaemonRPCError {
                throw error
            } catch {
                throw DaemonRPCError.applicationError("Failed to encode state snapshot: \(error)")
            }
        },

        // Private efficiency scorecard (ADR 0008; web parity #721). The web has
        // no Swift value types, so we build the ONE Core `ScorecardModel.build(...)`
        // here — off `appState.analyticsSnapshots` + `appState.prAttributions` —
        // and ship its flattened `ScorecardDTO`. Building the model server-side is
        // the single source of truth for the grade/throughput/baseline —
        // there is no JS re-implementation of the grading to keep in sync.
        // Read-only and always local (same posture as get-state).
        "get-scorecard": { _ in
            let dto = await MainActor.run { () -> ScorecardDTO in
                let now = Date()
                let model = ScorecardModel.build(
                    snapshots: Array(appState.analyticsSnapshots.values),
                    attributions: Array(appState.prAttributions.values),
                    now: now,
                    calendar: .current
                )
                // How often merged work needed the operator (crow#1812):
                // PR attributions and attention records, no telemetry.
                let attention = AttentionScorecard.build(
                    attributions: Array(appState.prAttributions.values),
                    snapshots: Array(appState.attentionSnapshots.values),
                    sessions: appState.sessions,
                    now: now,
                    calendar: .current
                )
                let telemetryEnabled = ConfigStore.loadConfig(devRoot: devRoot)?.telemetry.enabled ?? false
                return ScorecardDTO(
                    model,
                    telemetryEnabled: telemetryEnabled,
                    snapshotCount: appState.analyticsSnapshots.count,
                    // Manager rollups ride alongside the model rather than
                    // through it (#767) — see `ScorecardDTO.managerWeeks`.
                    managerUsage: Array(appState.managerUsageWeekly.values),
                    // Names for the per-Manager breakdown (CROW-983). Only
                    // live sessions resolve; a deleted Manager's persisted
                    // weeks still render, just without a name.
                    managerNames: Dictionary(
                        appState.managerSessions.map { ($0.id, $0.name) },
                        uniquingKeysWith: { first, _ in first }),
                    captureStatus: appState.telemetryCaptureStatus,
                    attention: attention
                )
            }
            do {
                guard case .object(let dict) = try JSONValue(encoding: dto) else {
                    throw DaemonRPCError.applicationError("scorecard did not encode to an object")
                }
                return dict
            } catch let error as DaemonRPCError {
                throw error
            } catch {
                throw DaemonRPCError.applicationError("Failed to encode scorecard: \(error)")
            }
        },

        // Manual scorecard rebuild (#745, #767) — backs the web Rebuild button,
        // the port of the desktop's `AppDelegate.rebuildScorecard()`. Backfills
        // snapshots for sessions recorded before snapshotting existed (without
        // re-running them), recomputes the ungraded Manager weekly rollups, and
        // refreshes the capture-status line. Idempotent, local-only, and a
        // no-op error when telemetry is off (there'd be no DB to read).
        "rebuild-scorecard": { _ in
            guard let rebuildScorecard else {
                throw DaemonRPCError.applicationError(
                    "Rebuilding the scorecard requires telemetry — enable it in Settings and restart crowd")
            }
            await rebuildScorecard()
            return ["rebuilt": .bool(true)]
        },

        // App config (the web Settings modal). Forward to the app when it's
        // running so its `saveSettings` side effects run (AppState mirror,
        // notification settings); read/write `{devRoot}/.claude/config.json`
        // directly when it's off so Settings still work headless (the app picks
        // up the change on next launch). Credential values are stripped on the
        // way out and preserved on the way in — never editable from the browser
        // (CROW-581, desktop-only creds). Only one writer at a time: forward when
        // reachable, else write locally.
        "get-config": { params in
            // Forward to the app when it's reachable AND recognizes the method;
            // otherwise read {devRoot}/.claude/config.json directly. The fallback
            // covers both the app being down (socket error) and an app too old to
            // know get-config (method-not-found) during a daemon-ahead rollout.
            let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
            let stripped = SettingsSecrets.strippedForTransport(config)
            guard let data = try? JSONEncoder().encode(stripped),
                  let json = String(data: data, encoding: .utf8) else {
                throw DaemonRPCError.applicationError("Failed to encode config")
            }
            // `configured` mirrors the desktop's first-run gate
            // (`ConfigStore.loadDevRoot() == nil`); `dev_root` itself is never
            // empty (cwd fallback), so it can't detect first-run. `default_dev_root`
            // lets the web wizard prefill step 1 without knowing $HOME (CROW-605).
            let defaultDevRoot = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Dev").path
            return [
                "config": .string(json),
                "dev_root": .string(devRoot),
                "app_running": .bool(false),
                "configured": .bool(ConfigStore.loadDevRoot() != nil),
                "default_dev_root": .string(defaultDevRoot),
                // Host capability: is the VS Code `code` CLI installed? Gates the
                // web "Open in VS Code" button, mirroring native `vsCodeAvailable`.
                // Computed here (not off `sessionService`) so it's independent of
                // tmux presence (CROW-749).
                "vs_code_available": .bool(SessionService.findVSCodeBinary() != nil),
                // Which Corveil org each stored gateway belongs to (CROW-1478),
                // so the Settings org picker can select it on every open. The
                // stripped config can't say: the key is blanked and every org
                // shares the base URL. Org id and name only.
                "gateway_orgs": gatewayOrgsJSON(config),
            ]
        },
        // Non-secret settings write. `defaults.binaries` is held to the same
        // local-direct bar as secret writes — the `/rpc` WebSocket handler rejects
        // that field change from non-local peers before this runs (review Yellow).
        // Scheduled `jobs` are NOT gated (CROW-665): an authenticated remote
        // session may edit them. Unix-socket / CLI callers are always local.
        "set-config": { params in
            guard let json = params["config"]?.stringValue,
                  let data = json.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(AppConfig.self, from: data) else {
                throw DaemonRPCError.invalidParams("config must be a valid AppConfig JSON string")
            }
            // `publicURL` (CROW-1705) is validated on every write path, this one
            // included, so a whole-config save can't store what
            // `mcp-public-url-set` would refuse.
            var incoming = decoded
            do {
                incoming.publicURL = try PublicURL.normalizeOptional(incoming.publicURL)
            } catch let error as PublicURL.Invalid {
                throw DaemonRPCError.invalidParams("publicURL: \(error.message)")
            }
            // The browser can't see or change credentials, so keep whatever is
            // already on disk (nil-current drops any credential shell — see
            // SettingsSecrets). Load+save under the shared lock so a concurrent
            // web-password-set / gateway-set / onJobRun can't clobber this
            // write (review #10).
            let managers = await MainActor.run { Set(appState.managerSessions.map(\.id)) }
            let merged: AppConfig
            do {
                merged = try ConfigStore.withConfigLock {
                    let current = ConfigStore.loadConfig(devRoot: devRoot)
                    var m = SettingsSecrets.preservingSecrets(incoming: incoming, current: current)
                    // A job's run state is the scheduler's: a modal opened
                    // before a run must not roll it back (CROW-1606), nor
                    // point a job back at a Manager the scheduler replaced
                    // (crow#1980).
                    m.jobs = JobConfig.preservingRunState(m.jobs, current: current?.jobs ?? []) {
                        managers.contains($0) || $0 == AppState.managerSessionID
                    }
                    // Trial flags (crow#1810) are written only by `flag-set` /
                    // `flag-verdict`, which stamp their dates: a modal opened
                    // before `crow flag on` must not roll the trial back. The
                    // stored block wins; with no config yet, take what came.
                    // Where the merge train acts has its own verb too
                    // (`merge-train-set`, crow#1983).
                    if let current {
                        m.experiments = current.experiments
                        m.mergeTrain = current.mergeTrain
                    }
                    m.defaults.corveilAutoUpdateOptOut = ConfigDefaults.stickyOptOutSentinel(
                        incoming: incoming.defaults.corveilAutoUpdateOptOut,
                        stored: current?.defaults.corveilAutoUpdateOptOut,
                        storedAutoUpdate: current?.defaults.corveilAutoUpdate,
                        incomingAutoUpdate: incoming.defaults.corveilAutoUpdate)
                    // CROW-2841: a workspace just added from the web arrives with no
                    // gateway (the web can't author one). On a managed / design-partner
                    // install, default each genuinely-new workspace to the org gateway
                    // + session log-sync so the audit plane is true by default — a
                    // no-op for self-hosted OSS, and never for a workspace that already
                    // existed (so a later opt-out sticks).
                    ManagedWorkspaceDefaults.applyToNewWorkspaces(
                        in: &m, previousWorkspaceIDs: Set((current?.workspaces ?? []).map(\.id)))
                    // Settings → Workspaces deletes and renames land here as a
                    // whole-config write: keep `defaults.managerWorkspace`
                    // following them, as `workspace-remove`/`-edit` do (CROW-1386).
                    m.reconcileManagerWorkspaceDefault(previousWorkspaces: current?.workspaces ?? [])
                    try ConfigStore.saveConfig(m, devRoot: devRoot)
                    return m
                }
            } catch {
                throw DaemonRPCError.applicationError("Failed to save config: \(error.localizedDescription)")
            }
            let stripped = SettingsSecrets.strippedForTransport(merged)
            guard let outData = try? JSONEncoder().encode(stripped),
                  let outJSON = String(data: outData, encoding: .utf8) else {
                throw DaemonRPCError.applicationError("Failed to encode config")
            }
            return ["config": .string(outJSON), "saved": .bool(true)]
        },

        // First-run setup wizard (CROW-605). Scaffolds the chosen dev root,
        // writes config.json + the App Support pointer, then asks the daemon to
        // re-exec so every subsystem that captured `devRoot` at startup adopts
        // the new path. Rejected once a pointer already exists.
        //
        // Local-direct only: the `/rpc` WebSocket handler rejects non-local
        // callers before this runs (review Yellow). Documented here so a future
        // Unix-socket / CLI path doesn't reintroduce a remote write+re-exec.
        "run-setup": { params in
            if ConfigStore.loadDevRoot() != nil {
                throw DaemonRPCError.invalidParams("Already configured — setup wizard is one-shot")
            }
            guard let rawRoot = params["dev_root"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawRoot.isEmpty else {
                throw DaemonRPCError.invalidParams("dev_root required")
            }
            let chosen = expandSetupDevRoot(rawRoot)
            guard !chosen.isEmpty else {
                throw DaemonRPCError.invalidParams("dev_root required")
            }
            guard let json = params["config"]?.stringValue,
                  let data = json.data(using: .utf8),
                  let config = try? JSONDecoder().decode(AppConfig.self, from: data) else {
                throw DaemonRPCError.invalidParams("config must be a valid AppConfig JSON string")
            }
            do {
                try ConfigStore.withConfigLock {
                    try Scaffolder(devRoot: chosen).scaffold(
                        workspaceNames: config.workspaces.map(\.name))
                    try ConfigStore.saveConfig(config, devRoot: chosen)
                    try ConfigStore.saveDevRoot(chosen)
                }
            } catch {
                throw DaemonRPCError.applicationError(
                    "Setup failed: \(error.localizedDescription)")
            }
            CrowDaemon.requestReexec()
            return ["ok": .bool(true), "dev_root": .string(chosen)]
        },
    ]
    return handlers
}

/// Expand a wizard-supplied `dev_root`: leading `~` → home; relative paths
/// resolve under home. Absolute paths pass through unchanged (CROW-605).
/// `get-config`'s `gateway_orgs` (CROW-1478): the Corveil org each stored
/// gateway was derived from, per ``CorveilGatewayMigration/managedOrgKey(for:config:)``
/// — the same match `crow corveil link` and the recording indicator use.
///
/// ```
/// { "manager": {"org_id", "org_name"},          // only when org-derived
///   "workspaces": { "<workspace uuid>": {"org_id", "org_name"} } }
/// ```
///
/// A gateway that isn't org-derived (manual, unset, or a connection that no
/// longer holds its key) has no entry. ⚠️ `get-config` reaches remote `/rpc`
/// peers, so this carries the org's id and name and nothing else: never a
/// key id, prefix, secret or header value.
func gatewayOrgsJSON(_ config: AppConfig) -> JSONValue {
    func org(_ gateway: WorkspaceGateway?) -> JSONValue? {
        guard let key = CorveilGatewayMigration.managedOrgKey(for: gateway, config: config) else {
            return nil
        }
        return .object(["org_id": .string(key.orgID), "org_name": .string(key.orgName)])
    }
    var result: [String: JSONValue] = [:]
    if let manager = org(config.managerGateway) { result["manager"] = manager }
    var workspaces: [String: JSONValue] = [:]
    for workspace in config.workspaces {
        if let entry = org(workspace.gateway) { workspaces[workspace.id.uuidString] = entry }
    }
    result["workspaces"] = .object(workspaces)
    return .object(result)
}

private func expandSetupDevRoot(_ raw: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if raw == "~" { return home }
    if raw.hasPrefix("~/") {
        return (home as NSString).appendingPathComponent(String(raw.dropFirst(2)))
    }
    if (raw as NSString).isAbsolutePath { return raw }
    return (home as NSString).appendingPathComponent(raw)
}

// MARK: - list-sessions-live snapshot (CROW-1180)

/// Immutable per-session copy of the fields `list-sessions-live` ships.
/// Copied on MainActor so JSON encode can run off it without tearing AppState.
struct LiveSessionSnapshot: Sendable {
    struct PRLink: Sendable {
        let label: String
        let url: String
    }

    let id: UUID
    let remoteControlActive: Bool
    let remoteControlAvailable: Bool
    let canDispatch: Bool
    /// **Merge PR** merges through the daemon, with or without a terminal
    /// (CROW-1598). False for GitLab, which keeps the prompt.
    let canDirectMerge: Bool
    /// The merge train acts in the PR's repo, so **Merge PR** puts it at the
    /// front of the train (crow#1983).
    var onMergeTrain = false
    let prStatus: PRStatus?
    let prLink: PRLink?
    let autoMerge: AutoMergeState?
    let autoRebase: AutoRebaseState?
    /// Nil for sessions with no live/snapshot aggregate, and for a Manager
    /// with no current-week usage — absence of the wire key is the empty state
    /// (CROW-722, CROW-1439).
    let analytics: SessionAnalyticsDTO?
    /// Work and review sessions: the PR's review and fix rounds and turns
    /// (crow#1911). Nil when none is recorded. Sent whatever debug mode says;
    /// only the badge that draws it is gated.
    var prRounds: PRRoundSummary? = nil
    /// The CI chip's facts (crow#2007). Nil with `ci.fullChip` off.
    var ciFull: CIFullSnapshot? = nil
    /// The PR's stuck reasons crowd hasn't worked out since it started, so
    /// that they are missing says nothing yet (crow#1928).
    var unsettledReasons: [String] = []
}

/// Walk `appState.sessions` and copy every field the live payload needs.
/// Must stay on MainActor: `SessionHookState` is actor-isolated, and readers
/// need a consistent copy of RC / PR / watcher / analytics inputs. `stored` is
/// where the per-PR rounds are read from, `trainRepos` where the merge train
/// acts, and `ciFull` where the CI chip's facts are, nil with its trial flag off.
/// `tracker` says which stuck reasons are still unsettled; without one, no PR
/// is ever read, so all of a PR's are.
@MainActor
func snapshotLiveSessions(
    from appState: AppState, stored: StoreData = StoreData(), now: Date = Date(),
    trainRepos: Set<String> = [], ciFull: CIFullChipSource? = nil, tracker: IssueTracker? = nil
) -> [LiveSessionSnapshot] {
    appState.sessions.map { session in
        let id = session.id
        let terminals = appState.terminals(for: id)
        let storedPRLink = appState.links(for: id).first(where: { $0.linkType == .pr })
        let prLink = storedPRLink.map { LiveSessionSnapshot.PRLink(label: $0.label, url: $0.url) }
        let prRounds = PRRoundHistory.Side(kind: session.kind) == nil ? nil : storedPRLink.flatMap { link in
            PRRoundSummary(
                history: stored.prRoundHistory?[link.url],
                ledger: stored.reviewRounds?[link.url] ?? link.reviewRounds)
        }

        // Per-session analytics strip (CROW-722). Work sessions prefer the live
        // in-memory hook aggregate (open sessions) and fall back to the durable
        // end-of-session snapshot (terminal sessions), mirroring
        // `writeAnalyticsSnapshot`'s own source preference. A Manager never
        // ends, so a lifetime total would grow without bound and shrink as rows
        // age out of retention; it shows its current ISO-week rollup instead —
        // the very row the Scorecard's Manager Usage card renders, so the two
        // agree by construction (CROW-1439). Never an all-zeros aggregate — the
        // web renders the strip only when this key is present.
        let analytics: SessionAnalyticsDTO?
        if session.isManager {
            if let week = appState.currentManagerWeek(for: id, now: now), !week.analytics.isEmpty {
                analytics = SessionAnalyticsDTO(managerWeek: week)
            } else {
                analytics = nil
            }
        } else if let live = appState.existingHookState(for: id)?.analytics, !live.isEmpty {
            analytics = SessionAnalyticsDTO(live: live, wallClockDuration: session.wallClockDuration)
        } else if let snapshot = appState.analyticsSnapshots[id.uuidString] {
            analytics = SessionAnalyticsDTO(snapshot: snapshot)
        } else {
            analytics = nil
        }

        return LiveSessionSnapshot(
            id: id,
            remoteControlActive: terminals.contains { appState.remoteControlActiveTerminals.contains($0.id) },
            remoteControlAvailable: AgentRegistry.shared.agent(for: session.agentKind)?.supportsRemoteControl ?? false,
            // PR quick-actions need a managed terminal to dispatch into —
            // mirrors native `canDispatchQuickAction`. The web disables the
            // quick-action buttons when false (CROW-749). An SDK session has
            // no terminal: its quick actions go to its runtime (crow#1623).
            // A terminal Manager's agent pane counts for a click (crow#2089).
            canDispatch: AutoRespondCoordinator.canDispatchQuickActions(session, appState: appState),
            canDirectMerge: AutoRespondCoordinator.supportsDirectMerge(
                session: session, links: appState.links(for: id)),
            onMergeTrain: storedPRLink.flatMap { CIQueueTracked.parse(url: $0.url) }
                .map { trainRepos.contains($0.repo.lowercased()) } ?? false,
            prStatus: appState.prStatus[id],
            prLink: prLink,
            autoMerge: appState.autoMergeState[id],
            autoRebase: appState.autoRebaseState[id],
            analytics: analytics,
            prRounds: prRounds,
            ciFull: ciFull?.snapshot(for: id),
            unsettledReasons: tracker?.unsettledStuckReasons(for: session)
                ?? (storedPRLink == nil ? [] : IssueTracker.prStuckReasons.sorted())
        )
    }
}

/// Build the `sessions` JSON object from an already-copied snapshot.
///
/// `nonisolated` is load-bearing: this is the work `sample` used to catch on
/// `com.apple.main-thread` (analytics DTO `JSONValue` encode). Must not hop
/// back to MainActor. JSONValue of an immutable copy cannot tear AppState.
nonisolated func encodeLiveSessions(_ snapshots: [LiveSessionSnapshot]) -> [String: JSONValue] {
    var out: [String: JSONValue] = [:]
    out.reserveCapacity(snapshots.count)
    for snap in snapshots {
        var entry: [String: JSONValue] = [
            "remote_control_active": .bool(snap.remoteControlActive),
            "remote_control_available": .bool(snap.remoteControlAvailable),
            "can_dispatch": .bool(snap.canDispatch),
            "can_direct_merge": .bool(snap.canDirectMerge),
        ]
        if snap.onMergeTrain { entry["on_merge_train"] = .bool(true) }
        entry["pr"] = snap.prStatus.map { .object(prStatusJSON($0)) }
            ?? .object(["has_pr": .bool(false)])
        if let prLink = snap.prLink {
            entry["pr_link"] = .object(["label": .string(prLink.label), "url": .string(prLink.url)])
        }
        // Auto-merge / auto-rebase are siblings of `pr`, not members of it
        // (#888 / #944). Absent key means "nothing to report".
        if let autoMerge = snap.autoMerge {
            entry["auto_merge_state"] = watcherStateJSON(autoMerge)
        }
        if let autoRebase = snap.autoRebase {
            entry["auto_rebase_state"] = watcherStateJSON(autoRebase)
        }
        if !snap.unsettledReasons.isEmpty {
            entry["unsettled_reasons"] = .array(snap.unsettledReasons.map(JSONValue.string))
        }
        if let ciFull = snap.ciFull {
            entry["ci_full"] = ciFull.json
        }
        if let dto = snap.analytics, let encoded = try? JSONValue(encoding: dto) {
            entry["analytics"] = encoded
        }
        // A count that isn't recorded has no key, so it can't read as 0.
        if let rounds = snap.prRounds {
            let counts = [
                "review_rounds": rounds.reviewRounds, "fix_rounds": rounds.fixRounds,
                "review_turns": rounds.reviewTurns, "work_turns": rounds.workTurns,
            ]
            entry["pr_rounds"] = .object(counts.compactMapValues { $0.map { .int($0) } })
        }
        out[snap.id.uuidString] = .object(entry)
    }
    return ["sessions": .object(out)]
}

/// Shared `{phase, reason, message, permanent}` wire shape for both watchers.
private func watcherStateJSON(phase: String, reason: String, message: String, permanent: Bool) -> JSONValue {
    .object([
        "phase": .string(phase),
        "reason": .string(reason),
        "message": .string(message),
        "permanent": .bool(permanent),
    ])
}

private func watcherStateJSON(_ state: AutoMergeState) -> JSONValue {
    watcherStateJSON(
        phase: state.phase.rawValue, reason: state.reason,
        message: state.message, permanent: state.permanent)
}

private func watcherStateJSON(_ state: AutoRebaseState) -> JSONValue {
    watcherStateJSON(
        phase: state.phase.rawValue, reason: state.reason,
        message: state.message, permanent: state.permanent)
}
