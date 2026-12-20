import Foundation
import CrowClaude
import CrowCodex
import CrowCore
import CrowCursor
import CrowGit
import CrowGrok
import CrowPersistence
import CrowProvider
import CrowTerminal

/// tmux surface lifecycle (CROW-1113), extracted from `SessionService`. Owns
/// store→state hydration, client-mode adopt, cold-start takeover + surface
/// rebuild, single-terminal recreate, per-terminal rehydration, the tmux
/// readiness bridge, orphan-window reaping/reconcile, the manual tmux-server
/// restart, and the mid-run crash auto-recovery (#588) — including the only
/// mutable crash-recovery state. Behavior-preserving: same adopt-first policy,
/// same forceRegister semantics, same crash-debounce, same readiness state
/// machine. Reaches `appState`, the shared **injected** `JSONStore`,
/// `hostBridge`, and the launch / Manager collaborators through an unowned
/// back-reference (ADR 0012 / #728). The public entry points +
/// takeover/recreate policy statics stay on `SessionService` as facades.
@MainActor
final class SessionSurfaceController {
    unowned let owner: SessionService
    private var appState: AppState { owner.appState }
    private var store: JSONStore { owner.store }
    private var hostBridge: HostBridge { owner.hostBridge }

    /// Wall-clock of the last crash auto-recovery, to debounce a tight
    /// crash → recover → crash loop (e.g. a broken tmux install).
    private var lastCrashRecoveryAt: Date?

    /// Force-clears `tmuxCrashRecovering` if readiness callbacks never settle
    /// (e.g. tmux unconfigured so no terminal was re-registered at all).
    private var crashRecoveryClearFallback: Task<Void, Never>?

    init(owner: SessionService) { self.owner = owner }

    // MARK: - Hydrate State from Store
    public func hydrateState() {
        let data = store.data
        appState.sessions = data.sessions
        // Mirror persisted analytics snapshots for the scorecard (#710) —
        // the web client can't read the store, so the scorecard computes from this.
        appState.analyticsSnapshots = data.analyticsSnapshots ?? [:]
        // Same for PR attributions: the v2 combined score's hygiene factor
        // (#699) reads this mirror; IssueTracker resyncs it after writes.
        appState.prAttributions = data.prAttributions ?? [:]
        // And the Manager weekly usage rollups (#745, CROW-983).
        appState.managerUsageWeekly = data.managerUsageWeekly ?? [:]
        // And the attention snapshots, for the Scorecard's Attention block
        // (crow#1812).
        appState.attentionSnapshots = data.attentionSnapshots ?? [:]

        // Migrate a legacy primary Manager (persisted as `.work` before
        // SessionKind.manager existed) to `.manager` BEFORE the per-session loop.
        // Otherwise the `!session.isManager` hydration branch clears its claude
        // command and reroutes it through the work-session auto-launch path,
        // silently dropping the Manager's --auto-permission-mode args (#316).
        // Persist so the upgrade is one-shot.
        if SessionService.migrateLegacyManagerKind(&appState.sessions) {
            store.mutate { data in
                _ = SessionService.migrateLegacyManagerKind(&data.sessions)
            }
        }

        // CROW-1244: sessions that only have an add-link ticket row
        // (`ticketURL` nil) still count as ticketed. Copy the first `.ticket`
        // link into ticketURL (+ provider/number) so auto-complete,
        // mark-in-review, and `can_set_project_status` see the same ticket
        // the sidebar already shows. Persist so the heal is one-shot.
        var adoptedTicketLink = false
        for i in appState.sessions.indices {
            let sid = appState.sessions[i].id
            let sessionLinks = data.links.filter { $0.sessionID == sid }
            guard appState.sessions[i].adoptTicketMetadataFromLinks(sessionLinks) else { continue }
            adoptedTicketLink = true
            if appState.sessions[i].codeProvider == nil,
               appState.sessions[i].provider?.isTaskOnly == true {
                let wtPath = appState.worktrees[sid]?
                    .first(where: { $0.isPrimary })?.worktreePath
                    ?? appState.worktrees[sid]?.first?.worktreePath
                appState.sessions[i].codeProvider = SessionService.resolvedCodeProvider(
                    forTask: appState.sessions[i].provider, worktreePath: wtPath)
            }
        }
        if adoptedTicketLink {
            store.mutate { data in
                for session in appState.sessions {
                    if let i = data.sessions.firstIndex(where: { $0.id == session.id }) {
                        data.sessions[i] = session
                    }
                }
            }
        }

        // Backfill provider from ticketURL for sessions that predate provider tracking
        for i in appState.sessions.indices {
            if appState.sessions[i].provider == nil, let url = appState.sessions[i].ticketURL {
                let detected = Validation.detectProviderFromURL(url)
                appState.sessions[i].provider = detected
                // Task-only trackers (Jira/Corveil) have no code backend — pair
                // with the workspace's code provider so PR/git flows resolve.
                if appState.sessions[i].codeProvider == nil, detected?.isTaskOnly == true {
                    let wtPath = appState.worktrees[appState.sessions[i].id]?
                        .first(where: { $0.isPrimary })?.worktreePath
                        ?? appState.worktrees[appState.sessions[i].id]?.first?.worktreePath
                    appState.sessions[i].codeProvider = SessionService.resolvedCodeProvider(forTask: detected, worktreePath: wtPath)
                }
            }
        }

        // One-time backfill: legacy review sessions were persisted before
        // `reviewAuthor` existed, so they show no author when the Reviews board
        // is empty. Re-fetch it from the PR and persist, once (CROW-593).
        owner.backfillReviewAuthors()

        // Restore persisted hook state so sidebar status colors reflect the true
        // state immediately on relaunch — before any live hook event arrives.
        // Since #330 the adopt path no longer re-runs `claude --continue`, so no
        // SessionStart fires to repopulate this; without restore the colors sit
        // on a stale default until the user next interacts with Claude (#367).
        // Restore only for sessions that still exist so stale entries for
        // deleted sessions are never resurrected.
        if let persisted = data.hookStates {
            let liveIDs = Set(appState.sessions.map(\.id))
            for (key, snapshot) in persisted {
                guard let sid = UUID(uuidString: key), liveIDs.contains(sid) else { continue }
                appState.restoreHookState(snapshot, for: sid)
            }
        }

        for session in appState.sessions {
            appState.worktrees[session.id] = data.worktrees.filter { $0.sessionID == session.id }
            appState.links[session.id] = data.links.filter { $0.sessionID == session.id }

            var terminals = data.terminals.filter { $0.sessionID == session.id }
            if !session.isManager {
                // Backward-compat migration: if no terminal is marked managed,
                // heuristically mark the first "Claude Code" terminal.
                let hasManagedTerminal = terminals.contains { $0.isManaged }
                if !hasManagedTerminal, let idx = terminals.firstIndex(where: {
                    $0.name == "Claude Code" || ($0.command?.contains("claude") ?? false)
                }) {
                    // Mutate in place so tmuxBinding (and every other field) is
                    // preserved — reconstructing via the memberwise init defaults
                    // tmuxBinding to nil and breaks adopt-on-relaunch (#374).
                    terminals[idx].isManaged = true
                }

                // For managed terminals, clear the claude command so they start as plain shells.
                // We'll send `claude --continue` after the surfaces are created.
                for i in terminals.indices {
                    if terminals[i].isManaged,
                       let cmd = terminals[i].command, cmd.contains("claude") {
                        // In-place so tmuxBinding survives the rebuild (#374).
                        terminals[i].command = nil
                    }
                }
            } else {
                // Manager terminal. Everything its relaunch needs — moving a
                // shared-cwd extra into its identity directory, the primary's
                // agent-kind reconcile, hook config, folder trust, gateway env
                // and the launch command — happens in `rebuildAllSurfaces` →
                // `refreshManagerLaunchCommands` (CROW-1538), the one path the
                // app and `crowd` share.
            }
            appState.terminals[session.id] = terminals

            // Pre-create terminalReadiness slots for managed work session
            // terminals so the readiness callbacks (surfaceCreated and
            // tmux's onReadinessChanged) have something to update. The
            // actual trackReadiness/registerTerminal call happens in
            // rehydrateTerminalSurface below.
            if !session.isManager {
                for terminal in terminals where terminal.isManaged {
                    appState.terminalReadiness[terminal.id] = .uninitialized
                    appState.autoLaunchTerminals.insert(terminal.id)
                }
            }
        }

        // Purge any persisted standalone-terminal rows left over from the
        // removed global-terminals feature — multiple Manager sessions replaced
        // it. These are never re-hydrated or rendered, so drop them from disk
        // so they don't accumulate across launches.
        if data.terminals.contains(where: { $0.sessionID == AppState.globalTerminalSessionID }) {
            store.mutate { data in
                data.terminals.removeAll { $0.sessionID == AppState.globalTerminalSessionID }
            }
        }

        // Wire the readiness callback and re-hydrate every persisted terminal.
        // Since #330 the tmux server outlives the app, so on launch
        // rehydrateTerminalSurface adopts the persisted window when it's still
        // live and only re-registers a fresh one as a fallback (post-reboot,
        // closed window, or a legacy socket). `forceRegister: false` keeps that
        // adopt-first behavior; the manual "Restart tmux Server" path passes
        // true. If both adopt and register fail (e.g. tmux uninstalled) the row
        // is left as-is and simply won't render this launch.
        rebuildAllSurfaces(forceRegister: false)
    }

    /// Wire the tmux readiness callback, then re-register a tmux window and
    /// relaunch claude for every persisted terminal across all sessions. Shared
    /// by `hydrateState` (launch) and `restartTmuxServer` (manual recycle).
    ///
    /// `forceRegister: true` drops each terminal's persisted `tmuxBinding` so
    /// `rehydrateTerminalSurface` always takes the `registerTerminal` path —
    /// used after the server was killed, when every binding is dead — and
    /// re-arms the managed work terminals' readiness/auto-launch state so the
    /// fresh shell's `.shellReady` fire drives `launchClaude`. On launch the
    /// pre-seed already happened in `hydrateState`, so `forceRegister: false`
    /// skips it and preserves the adopt-first behavior.
    ///
    /// Each per-terminal rehydration is dispatched as its own @MainActor task
    /// so the run loop can service AppKit/SwiftUI between them. Running the loop
    /// synchronously pinned the main actor for seconds on profiles with many
    /// persisted rows (each `registerTerminal` spawns a subprocess) — #293.
    /// Client-mode surface adoption (ADR 0007; CROW-581, Stage 3b/F). Attach
    /// in-process to the tmux windows `crowd` created — the terminals in a
    /// `get-state` snapshot — so they render and take input, WITHOUT ever
    /// spawning a fresh window or writing the store: `crowd` owns spawning and
    /// the store in client mode. Only adopts windows this process hasn't
    /// registered yet, so it's cheap and idempotent to call after every hydrate.
    /// Unlike `rebuildAllSurfaces`, a failed adopt is logged and skipped (the
    /// window simply won't render) rather than recreated.
    @MainActor
    public func adoptExistingSurfaces() {
        wireTerminalReadiness()
        for terminals in appState.terminals.values {
            for terminal in terminals {
                guard let binding = terminal.tmuxBinding,
                      !TmuxBackend.shared.isRegistered(id: terminal.id) else { continue }
                do {
                    try TmuxBackend.shared.adoptTerminal(id: terminal.id, binding: binding, trackReadiness: false)
                } catch {
                    CrowLog.info("[SessionService] client-mode adopt failed for \(terminal.id): \(error.localizedDescription)")
                }
            }
        }
    }

    @MainActor
    public func rebuildAllSurfaces(forceRegister: Bool = false) {
        // Wire BEFORE re-registering so the sentinel's .shellReady is never lost.
        wireTerminalReadiness()
        // CROW-1538: before any window is registered, rebuild each Manager's
        // launch command from its session as it is NOW. The per-terminal tasks
        // below seed from `appState.terminals`, so this is the command a
        // recreated Manager window runs.
        // The cwds before the refresh below moves an extra Manager out of the
        // shared dev root (CROW-1281): a pre-tag window is still running where
        // it started, and the migration proves it by that directory.
        let cwdsBeforeRefresh = Dictionary(
            appState.terminals.values.flatMap { $0 }.map { ($0.id, $0.cwd) },
            uniquingKeysWith: { first, _ in first })
        // And the bindings: the refresh drops the binding of the primary's
        // agent pane when it moves it to the dev root (crow#1348), while its
        // old window, perhaps a pre-tag one, is still running.
        let bindingsBeforeRefresh = Dictionary(
            appState.terminals.values.flatMap { $0 }.compactMap { t in t.tmuxBinding.map { (t.id, $0) } },
            uniquingKeysWith: { first, _ in first })
        let relaunchedElsewhere = refreshManagerLaunchCommands()
        // CROW-1565: on a warm rebuild, tag each pre-CROW-1539 window that
        // provably belongs to its terminal, so the tag-only adopt below takes
        // it in place instead of registering a second window running the same
        // conversation. Synchronous and before any per-terminal task, so every
        // candidate is decided together (a window two terminals claim goes to
        // neither). A pane the refresh moved offers its old binding and folder
        // too, so its pre-tag window is tagged and then killed below. Then log
        // the windows still untagged: the tasks below never tag an existing
        // window, so nothing will own them and the operator has to close them
        // by hand. Only the kill of a moved pane's windows closes anything.
        if !forceRegister {
            let devRoot = owner.managerDevRoot()
            var legacy: [TmuxLegacyCandidate] = []
            for session in appState.sessions {
                for terminal in appState.terminals[session.id] ?? [] {
                    guard let binding = terminal.tmuxBinding
                            ?? (relaunchedElsewhere.contains(terminal.id) ? bindingsBeforeRefresh[terminal.id] : nil)
                    else { continue }
                    legacy.append(TmuxLegacyCandidate(
                        terminalID: terminal.id, binding: binding, cwd: terminal.cwd,
                        alsoStartedIn: Self.legacyStartDirectories(
                            cwd: terminal.cwd, cwdBeforeRefresh: cwdsBeforeRefresh[terminal.id],
                            session: session, devRoot: devRoot)))
                }
            }
            owner.legacyWindowMigrator(legacy)
        }
        killWindowsLeftBehind(relaunchedElsewhere)
        if !forceRegister {
            TmuxBackend.shared.reportUntaggedCockpitWindows()
        }

        for session in appState.sessions {
            guard var terminals = appState.terminals[session.id] else { continue }
            let isManagerSession = session.isManager
            let sid = session.id

            // Seed managed work terminals' readiness + auto-launch, and on a
            // forced rebuild clear any stored claude command. `forceRegister`
            // resets every readiness slot (dead server → the fresh shell's
            // `.shellReady` relaunches `claude --continue`); the normal adopt
            // path fills only a MISSING slot, which the headless daemon needs:
            // it calls `rebuildAllSurfaces` directly rather than via
            // `hydrateState` (where the app pre-seeds this), and the adopt
            // branch only promotes an *existing* slot to `.agentLaunched`
            // (`if terminalReadiness[id] != nil`). Without a non-nil slot the
            // adopted work terminal's readiness stays nil, so the auto-refine
            // idle-gate (`IssueTracker.isManagedTerminalIdle`, which requires
            // `.agentLaunched`) can never become true and "changes requested"
            // never dispatches with the app down (CROW-581). Only-fill-when-nil
            // on the normal path so a prior adopt's live `.agentLaunched` isn't
            // clobbered on a later takeover.
            if !isManagerSession {
                for i in terminals.indices where terminals[i].isManaged {
                    let tid = terminals[i].id
                    if forceRegister || appState.terminalReadiness[tid] == nil {
                        appState.terminalReadiness[tid] = .uninitialized
                        appState.autoLaunchTerminals.insert(tid)
                    }
                    // Mirror the hydrate-clear (#374/#588): on a forced rebuild a
                    // managed terminal must never re-run a stored claude command
                    // verbatim — the relaunch goes through autoLaunchCommand
                    // (`claude --continue`) instead. In-memory rows are already
                    // nil today (the new-terminal RPC persists nil); this makes
                    // the re-run-the-initial-plan failure impossible (#588).
                    if forceRegister, let cmd = terminals[i].command, cmd.contains("claude") {
                        terminals[i].command = nil
                    }
                }
                appState.terminals[session.id] = terminals
            }

            for original in terminals {
                let trackReadiness = !isManagerSession && original.isManaged
                // Server was just killed → binding is dead. Drop it so
                // rehydrateTerminalSurface skips adopt and registers a fresh
                // window (and persists the new windowIndex).
                var seed = original
                if forceRegister { seed.tmuxBinding = nil }
                // Capture `owner` strongly so the rehydration completes even if
                // the caller drops its `SessionService` reference before this
                // task runs — the exact lifetime the pre-CROW-1113 strong `self`
                // (then the SessionService itself) capture provided. `self` (this
                // controller) is captured strongly too but reaches state through
                // the now-`unowned` `owner`, so retaining `self` alone would leave
                // `owner` dangling.
                Task { @MainActor [owner] in
                    _ = owner
                    let updated = self.rehydrateTerminalSurface(seed, trackReadiness: trackReadiness)
                    self.applyRehydrationResult(sessionID: sid, original: seed, updated: updated)
                }
            }
        }
    }

    /// Kill every window tagged for a terminal the refresh moved to a new
    /// folder (the primary Manager's agent pane, crow#1348), before the
    /// per-terminal tasks open its new one. Runs after the CROW-1565
    /// migration, which tags such a terminal's pre-tag window when it can prove
    /// it, so a warm upgrade from an untagged build doesn't leave the old agent
    /// running beside the new window on the same conversation.
    @MainActor
    private func killWindowsLeftBehind(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for terminal in appState.terminals.values.flatMap({ $0 }) where ids.contains(terminal.id) {
            let killed = owner.ownedWindowKiller(terminal)
            CrowLog.info("[CrowTelemetry manager:old-window-killed terminal=\(terminal.id) "
                + "killed_windows=\(killed)] (crow#1348)")
        }
    }

    /// Directories a terminal's pre-tag window may have been started in,
    /// besides its current `cwd` (CROW-1565 review). The migration proves a
    /// window by `pane_start_path`, which never moves, while an extra Manager's
    /// stored cwd does: `relocateManagerCwd` moves it from the shared dev
    /// root into the Manager's identity directory (CROW-1281), either in this
    /// rebuild (`cwdBeforeRefresh` still holds the dev root) or on an earlier
    /// restart whose adopt kept the old window running in the dev root. So a
    /// cwd that is exactly where relocation sends this Manager also accepts
    /// the dev root. The wrapper-pid proof still has to match.
    nonisolated static func legacyStartDirectories(
        cwd: String, cwdBeforeRefresh: String?, session: Session, devRoot: String?
    ) -> [String] {
        var directories: [String] = []
        if let before = cwdBeforeRefresh, before != cwd { directories.append(before) }
        if session.isManager, session.id != AppState.managerSessionID, let devRoot,
           ManagerIdentity.resolvedCwd(requested: devRoot, sessionID: session.id,
                                       isPrimary: false, devRoot: devRoot) == cwd,
           !directories.contains(devRoot) {
            directories.append(devRoot)
        }
        return directories
    }

    /// Rebuild every Manager terminal's launch command from its session's
    /// current state — agent kind, name, `harnessConversationID`, cwd, and the
    /// remote-control / auto-permission settings — via `managerCommand(for:cwd:)`
    /// (CROW-1538). A Manager launches its agent directly as the window's
    /// command, so a stored string goes stale the moment the agent `/clear`s,
    /// `/resume`s or is renamed. Before this ran on the daemon's cold start,
    /// `crowd` relaunched Managers from that stale string: a blank conversation
    /// (no `--resume`), an old one (an outdated `--resume <id>`), or an old
    /// `--name 'Manager 2'`. The new conversation's hooks then overwrote
    /// `harnessConversationID`.
    ///
    /// Runs at the top of `rebuildAllSurfaces`, the path every relaunch takes
    /// (the daemon's `takeOverTerminalSurfaces`, `restartTmuxServer`, and the
    /// app's `hydrateState`), so the command is built at launch time and before
    /// the agent starts. A Manager without a conversation id still gets a fresh
    /// launch (the builder omits resume). Rows with no command (a plain shell)
    /// are left alone. Changed commands are written back so `store.json` stays
    /// truthful for anything that reads it. Work sessions are untouched.
    ///
    /// Each Manager that runs an agent first gets `prepareManagerLaunch` for
    /// its reconciled kind (hook config, folder trust, gateway env), so a
    /// primary switched to another harness while `crowd` was down relaunches
    /// with that harness's writes, not the previous one's (CROW-1538 review).
    ///
    /// Before any of that, each Manager's terminals move to where that
    /// Manager runs (`relocateManagerCwd`), and the move is persisted: an extra
    /// Manager still at the shared `{devRoot}` into its identity directory
    /// (CROW-1281), and a primary saved outside `{devRoot}` back to it
    /// (crow#1348). Otherwise the launch writes would land in the wrong
    /// folder: an extra's in the primary's `.claude/settings.local.json`, last
    /// writer wins (ADR 0028), and the primary's in a folder without the
    /// `/crow-*` skills. Returns the terminals it moved off their window, for
    /// `rebuildAllSurfaces` to kill what still runs there.
    @MainActor
    @discardableResult
    func refreshManagerLaunchCommands() -> Set<UUID> {
        let devRoot = owner.managerDevRoot()
        var unboundTerminals: Set<UUID> = []
        for original in appState.sessions where original.isManager {
            guard var terminals = appState.terminals[original.id], !terminals.isEmpty else { continue }
            var session = reconcilePrimaryManagerAgentKind(original)
            let (moved, unbound) = relocateManagerCwd(&session, terminals: &terminals, devRoot: devRoot)
            unboundTerminals.formUnion(unbound)
            var changed: [UUID: String] = [:]
            var prepared: Set<String> = []
            for i in terminals.indices where terminals[i].command != nil {
                let cwd = terminals[i].cwd
                if prepared.insert(cwd).inserted {
                    if let preparer = owner.managerLaunchPreparer {
                        preparer(session, cwd)
                    } else {
                        prepareManagerLaunch(session, cwd: cwd)
                    }
                }
                let rebuilt = owner.managerCommand(for: session, cwd: cwd, devRoot: devRoot)
                // Remote-control bookkeeping reflects what the command actually
                // carries: a Cursor Manager omits `--rc` even though Cursor
                // reports the capability (CROW-433 review).
                if ManagerSessionController.managerCommandCarriesRemoteControl(rebuilt) {
                    appState.remoteControlActiveTerminals.insert(terminals[i].id)
                } else {
                    appState.remoteControlActiveTerminals.remove(terminals[i].id)
                }
                guard terminals[i].command != rebuilt else { continue }
                // In place, so tmuxBinding and every other field survive (#374).
                terminals[i].command = rebuilt
                changed[terminals[i].id] = rebuilt
            }
            guard !changed.isEmpty || !moved.isEmpty else { continue }
            appState.terminals[session.id] = terminals
            if !changed.isEmpty {
                CrowLog.info("[CrowTelemetry manager:command_rebuilt session=\(session.id) terminals=\(changed.count)]")
            }
            store.mutate { data in
                for i in data.terminals.indices {
                    let id = data.terminals[i].id
                    if let cwd = moved[id] { data.terminals[i].cwd = cwd }
                    if unbound.contains(id) { data.terminals[i].tmuxBinding = nil }
                    if let command = changed[id] { data.terminals[i].command = command }
                }
            }
        }
        return unboundTerminals
    }

    /// Move a Manager's terminals to where that Manager runs, in place, before
    /// the launch writes and the command rebuild (both depend on the cwd).
    /// Returns the new cwd per moved terminal and the terminals whose window
    /// binding was dropped, for the caller to persist. With no development
    /// root (`managerDevRoot` nil: nothing configured) nothing moves.
    ///
    /// - An **extra** Manager whose terminals still sit at the shared
    ///   `{devRoot}` moves into its identity directory (CROW-1281). Any cwd
    ///   that is already its own stays put (`ManagerIdentity.resolvedCwd`).
    /// - The **primary**'s agent pane moves to `{devRoot}` when it was saved
    ///   anywhere else (crow#1348). `ensureManagerSession` creates it at
    ///   `{devRoot}`, but only when it has no terminal, so a `crowd` that once
    ///   ran without a configured root (on its process CWD: the crow checkout
    ///   the desktop app spawns it from, or wherever it ran before the setup
    ///   wizard) kept it in that folder on every boot. Claude Code there can't
    ///   see the `/crow-*` skills in `{devRoot}/.claude/skills/`. The pane
    ///   keeps its id and loses its binding, so the rebuild opens a new window
    ///   in `{devRoot}` rather than adopting the old one. The caller
    ///   (`rebuildAllSurfaces`) kills a window still running it (a warm
    ///   restart) once the CROW-1565 migration has had the chance to tag a
    ///   pre-tag one. The new window resumes the same conversation by id
    ///   (`managerCommand`) when the harness resumes an id from any folder
    ///   (Claude Code 2.1.223+); otherwise it starts a new conversation in
    ///   `{devRoot}` (`keepOrSetAsideMovedConversation`). The primary's Shell
    ///   tabs stay where they are, and nothing in the old folder is deleted:
    ///   its `.claude/settings.local.json` may belong to a real project.
    @MainActor
    private func relocateManagerCwd(
        _ session: inout Session, terminals: inout [SessionTerminal], devRoot: String?
    ) -> (moved: [UUID: String], unbound: Set<UUID>) {
        guard let devRoot = devRoot?.trimmingCharacters(in: .whitespacesAndNewlines),
              !devRoot.isEmpty else { return ([:], []) }
        var moved: [UUID: String] = [:]
        var unbound: Set<UUID> = []
        if session.id == AppState.managerSessionID {
            for i in terminals.indices where terminals[i].isAgentSurface(session: session) {
                let saved = terminals[i]
                guard !ManagerSessionController.isSameDirectory(saved.cwd, devRoot) else { continue }
                terminals[i].cwd = devRoot
                terminals[i].tmuxBinding = nil
                moved[saved.id] = devRoot
                unbound.insert(saved.id)
                CrowLog.info("[CrowTelemetry manager:cwd-reconciled from=\(saved.cwd) to=\(devRoot) "
                    + "terminal=\(saved.id)] (crow#1348)")
            }
            guard !moved.isEmpty else { return (moved, unbound) }
            // Its previous agent is gone or about to be replaced: that
            // agent's SessionStart must not read as "composer ready"
            // (CROW-1233 review).
            appState.resetHookStateForAgentRelaunch(sessionID: session.id)
            keepOrSetAsideMovedConversation(&session)
            return (moved, unbound)
        }
        for i in terminals.indices {
            let isolated = ManagerIdentity.resolvedCwd(
                requested: terminals[i].cwd, sessionID: session.id,
                isPrimary: false, devRoot: devRoot)
            guard isolated != terminals[i].cwd else { continue }
            ManagerIdentity.prepareDirectory(at: isolated, orchestrationRoot: devRoot)
            terminals[i].cwd = isolated
            moved[terminals[i].id] = isolated
        }
        if !moved.isEmpty {
            CrowLog.info("[CrowTelemetry manager:cwd_isolated session=\(session.id) terminals=\(moved.count)]")
        }
        return (moved, unbound)
    }

    /// After the primary Manager moved to `{devRoot}` (crow#1348): keep its
    /// conversation when its harness resumes an id from any folder
    /// (`CodingAgent.resumesConversationFromAnyFolder`: Claude Code 2.1.223+).
    /// Otherwise set it aside, so the relaunch starts a new conversation in
    /// the root. Without that, a folder-scoped resume (Grok `-c`, `muse
    /// resume`) would continue whatever session last ran in the root, and an
    /// unverified resume-by-id could fail to open. The old conversation stays
    /// in the session's history and on disk. In memory and in the store.
    @MainActor
    private func keepOrSetAsideMovedConversation(_ session: inout Session) {
        guard session.harnessConversationID != nil else { return }
        let follows = AgentRegistry.shared.agent(for: session.agentKind)?.resumesConversationFromAnyFolder ?? false
        CrowLog.info("[CrowTelemetry manager:cwd-reconciled-conversation session=\(session.id) "
            + "harness=\(session.agentKind.rawValue) conversation=\(follows ? "kept" : "new")] (crow#1348)")
        guard !follows else { return }
        session.setAsideHarnessConversation()
        let id = session.id
        if let idx = appState.sessions.firstIndex(where: { $0.id == id }) {
            appState.sessions[idx].setAsideHarnessConversation()
        }
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                data.sessions[i].setAsideHarnessConversation()
            }
        }
    }

    /// What a Manager launch writes besides its command, for the agent that
    /// will actually start (CROW-1538 review). Same writes, same order as
    /// `createManagerTerminal`; before this they ran on relaunch only from
    /// the app's `hydrateState`, which `crowd` never enters:
    ///
    /// 1. Hook config in `cwd` (CROW-539) and the agent's MCP bridge sync. It
    ///    first removes other agents' hook configs there, except Claude's:
    ///    that removal is wholesale and would take a user's own dev-root
    ///    hooks with it, so a prior Claude Manager's hook entries stay (the
    ///    known limitation in `writeManagerHookConfig`, #861).
    /// 2. Folder trust for the agent's own store (CROW-600: Claude, Codex,
    ///    Grok), plus the `--add-dir` root of an isolated extra Claude Manager.
    /// 3. Gateway env last, so its 0o600 re-apply is the final write. A Claude
    ///    Manager gets its gateway; a Grok/Codex Manager, which compat-loads
    ///    `.claude/settings.local.json`, gets it cleared so a prior Claude
    ///    Manager's bearer doesn't linger (#861).
    ///
    /// `seedTrust` replaces step 2 in tests, which must not write the user's
    /// global trust stores (ADR 0012).
    @MainActor
    func prepareManagerLaunch(
        _ session: Session, cwd: String,
        seedTrust: (@MainActor (Session, String) -> Void)? = nil
    ) {
        owner.writeManagerHookConfig(for: session, dirPath: cwd)
        if let seedTrust {
            seedTrust(session, cwd)
        } else {
            SessionService.prepareWorktreeForAgentLaunch(
                agentKind: session.agentKind, sessionKind: session.kind, sessionID: session.id,
                worktreePath: cwd,
                ownership: SessionService.HookOwnership.snapshot(
                    appState, crowPath: owner.managerCrowBinary()))
            if session.agentKind == .claudeCode,
               let extra = ManagerIdentity.additionalDirectory(
                    for: session, cwd: cwd, devRoot: owner.managerDevRoot()) {
                ClaudeTrustSeeder.seedTrust(projectPath: extra)
            }
        }
        owner.writeManagerGatewayEnv(
            managerKind: session.agentKind, dirPath: cwd,
            sessionID: session.id, workspaceTag: session.managerWorkspaceTag)
    }

    /// Reconcile the PRIMARY Manager's `agentKind` to Settings, in `appState`
    /// and the store, and return the session as reconciled. Extra Managers keep
    /// their one-shot "+" picker override (CROW-433 / #582) — flipping them would
    /// pair a persisted Cursor chatId with a Claude `--resume` (CROW-1281). When
    /// the primary's kind does change, the prior harness id is dropped, the same
    /// way `handoffAgent` does (CROW-1281 review).
    @MainActor
    private func reconcilePrimaryManagerAgentKind(_ session: Session) -> Session {
        var reconciled = session
        guard SessionService.reconcilePrimaryManagerAgentKind(
            &reconciled, configuredKind: appState.agentKind(for: .manager)) else { return session }
        if let idx = appState.sessions.firstIndex(where: { $0.id == session.id }) {
            appState.sessions[idx].agentKind = reconciled.agentKind
            appState.sessions[idx].harnessConversationID = reconciled.harnessConversationID
        }
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == session.id }) {
                data.sessions[i].agentKind = reconciled.agentKind
                data.sessions[i].harnessConversationID = reconciled.harnessConversationID
            }
        }
        return reconciled
    }

    /// Cold-start terminal takeover for the headless daemon (CROW-747). Probes
    /// whether the tmux cockpit session survived, then restores accordingly:
    ///
    ///   - **Cockpit alive** — a warm `crowd` restart: the daemon process
    ///     bounced but tmux and its windows kept running, so each agent is still
    ///     live in its pane. Adopt the surviving windows in place via
    ///     `rebuildAllSurfaces(forceRegister: false)`; nothing is relaunched.
    ///   - **Cockpit gone** — a machine reboot or `tmux kill-server`: the server
    ///     and every window (and the agent process inside each) were destroyed,
    ///     but session metadata persisted to disk. Recreate each persisted
    ///     terminal's window and relaunch its session's agent via
    ///     `rebuildAllSurfaces(forceRegister: true)` — the same
    ///     recreate-and-relaunch machinery the mid-run crash auto-recovery uses
    ///     (#588). Work / job / review relaunch through `launchAgent →
    ///     agent.autoLaunchCommand` (cwd-scoped `--continue`; Codex resumes the
    ///     session's own thread by id, CROW-1542).
    ///     Manager terminals relaunch with a command `rebuildAllSurfaces`
    ///     rebuilds from the session first (`refreshManagerLaunchCommands`,
    ///     CROW-1538): resume-by-id when a harness conversation id is persisted
    ///     (CROW-1281), never cwd-scoped `--continue`.
    ///
    /// Correct against the warm-restart regression the ticket warns about:
    /// `forceRegister: true` is gated on the server actually being gone, so a
    /// live pane is never re-registered and no agent is double-launched into a
    /// running one. Returns whether the recreate path was taken (for tests).
    @MainActor
    @discardableResult
    public func takeOverTerminalSurfaces() -> Bool {
        let recreate = Self.shouldRecreateSurfacesOnTakeover(
            cockpitSessionIsLive: TmuxBackend.shared.cockpitSessionIsLive())
        CrowLog.info(recreate
            ? "[CrowTelemetry takeover:recreate] tmux cockpit gone (reboot/kill-server) — recreating windows + relaunching agents (CROW-747)"
            : "[CrowTelemetry takeover:adopt] tmux cockpit alive — adopting surviving surfaces in place")
        rebuildAllSurfaces(forceRegister: recreate)
        return recreate
    }

    /// Pure takeover policy (CROW-747): recreate + relaunch when the cockpit
    /// session did NOT survive (reboot / server kill), adopt when it did (warm
    /// crowd restart). Split out so the decision is unit-testable without tmux.
    nonisolated static func shouldRecreateSurfacesOnTakeover(cockpitSessionIsLive: Bool) -> Bool {
        !cockpitSessionIsLive
    }

    /// Commit the result of a per-terminal rehydration task back to
    /// `appState.terminals`, locating the row by ID since the array may
    /// have shifted while the task awaited. If the `tmuxBinding` changed
    /// (re-registration bound a new window index), persist the updated row.
    @MainActor
    private func applyRehydrationResult(sessionID: UUID, original: SessionTerminal, updated: SessionTerminal) {
        if var terminals = appState.terminals[sessionID],
           let idx = terminals.firstIndex(where: { $0.id == updated.id }) {
            terminals[idx] = updated
            appState.terminals[sessionID] = terminals
        }
        if updated.tmuxBinding != original.tmuxBinding {
            store.mutate { data in
                if let i = data.terminals.firstIndex(where: { $0.id == updated.id }) {
                    data.terminals[i] = updated
                }
            }
        }
    }

    /// Heal one terminal whose tmux window is stuck with degraded scrollback —
    /// created before the current `crow-tmux.conf` so it's frozen in the
    /// alternate-screen buffer and/or capped at the old 5000-line history-limit,
    /// neither of which tmux can fix in place (CROW-804). Kills the degraded
    /// window and rebuilds a fresh, correctly-configured one (50000-line main
    /// buffer), relaunching the agent — the exact per-terminal work
    /// `rebuildAllSurfaces(forceRegister:true)` does on a cold-start takeover,
    /// applied to a single terminal on user request. Returns whether a recreate
    /// was performed (false if the terminal wasn't found).
    ///
    /// The **primary** Manager terminal has its own purpose-built recreate that
    /// preserves `managerSessionID` and re-arms the exit monitor, so it delegates
    /// to `restartManager`. Secondary Manager sessions (also `kind == .manager`,
    /// but NOT the well-known primary) fall through to the general rehydrate path
    /// — `restartManager` hard-codes `AppState.managerSessionID`, so routing them
    /// there would restart the *primary* Manager and leave the selected window
    /// untouched (review). Their command-launches-agent terminal re-runs its
    /// stored `managerCommand` via `registerTerminal` on rehydrate, healing the
    /// correct window. Recreating interrupts whatever agent is running in the
    /// window — the caller is expected to have confirmed with the user first.
    @MainActor
    @discardableResult
    public func recreateTerminalSurface(sessionID: UUID, terminalID: UUID, devRoot: String) -> Bool {
        guard appState.sessions.contains(where: { $0.id == sessionID }),
              let terminal = appState.terminals(for: sessionID).first(where: { $0.id == terminalID }) else {
            CrowLog.info("[SessionService] recreateTerminalSurface: terminal \(terminalID) not found in session \(sessionID)")
            return false
        }

        // Only the PRIMARY Manager routes to its dedicated recreate — that path
        // is keyed on the well-known managerSessionID. Everything else (work,
        // review, job, AND secondary Managers) heals via the rehydrate path.
        if Self.shouldRestartPrimaryManagerOnRecreate(sessionID: sessionID) {
            owner.restartManager(devRoot: devRoot)
            return true
        }

        wireTerminalReadiness()

        let trackReadiness = terminal.isManaged
        // Register-then-kill (review): register the fresh window FIRST and only
        // drop the old (degraded) window once the replacement is bound. On a
        // register failure the old window stays live, so the terminal remains
        // degraded-but-live (still badged + recreatable) instead of unbound with
        // a dead pane. A brief duplicate-agent overlap is the accepted cost.
        //
        // CROW-1539: the old window is identified by its verified tmux window
        // id, read now, while the binding still points at it — never by the
        // persisted index, which may by now name another session's window.
        // Nil when the terminal is unbound or its binding is stale; then the
        // recreate just replaces the record and kills nothing.
        let oldWindowID = TmuxBackend.shared.verifiedWindowID(for: terminalID)
        // Snapshot the readiness state we're about to re-arm so a failed register
        // can restore it — otherwise a managed terminal is left half-armed
        // pointing at a window that never got created.
        let priorReadiness = appState.terminalReadiness[terminalID]
        let priorAutoLaunch = appState.autoLaunchTerminals.contains(terminalID)

        var seed = terminal
        seed.tmuxBinding = nil
        // Extra Manager recreate: rebuild the launch line so a conversation id
        // captured since last hydrate actually reaches `--resume` (CROW-1281).
        // Primary Manager already rebuilds via `restartManager` →
        // `createManagerTerminal`.
        if let session = appState.sessions.first(where: { $0.id == sessionID }),
           session.isManager, seed.command != nil {
            seed.command = owner.managerCommand(for: session, cwd: seed.cwd)
        }
        // Re-arm managed work terminals so the fresh shell's `.shellReady` drives
        // the agent relaunch via `claude --continue` (never the stored initial
        // command) — same seeding as `rebuildAllSurfaces(forceRegister:true)`.
        if trackReadiness {
            appState.terminalReadiness[terminalID] = .uninitialized
            appState.autoLaunchTerminals.insert(terminalID)
            if let cmd = seed.command, cmd.contains("claude") {
                seed.command = nil
            }
        }

        CrowLog.info("[CrowTelemetry tmux:scrollback_recreate terminal=\(terminalID) session=\(sessionID)]")
        let updated = rehydrateTerminalSurface(seed, trackReadiness: trackReadiness)

        guard updated.tmuxBinding != nil else {
            // Register failed. Leave the terminal exactly as it was — the old
            // window is untouched (still live/degraded), so restore the readiness
            // we re-armed and report failure. The RPC surfaces it and the ⚠ /
            // Recreate affordance persists for a retry (review).
            CrowLog.info("[SessionService] recreateTerminalSurface: re-register failed for \(terminalID); keeping the existing degraded window")
            if trackReadiness {
                appState.terminalReadiness[terminalID] = priorReadiness
                if !priorAutoLaunch { appState.autoLaunchTerminals.remove(terminalID) }
            }
            return false
        }

        // Replacement bound — persist the new window index, then drop the old
        // degraded window so its (now-duplicate) agent doesn't linger.
        applyRehydrationResult(sessionID: sessionID, original: seed, updated: updated)
        // Re-verified at kill time: the replacement carries the same tag but a
        // different window id, so only the old window can match.
        if let oldWindowID {
            TmuxBackend.shared.killWindow(windowID: oldWindowID, ifOwnedBy: terminalID)
        }
        // Replacement window relaunches the agent. Drop the previous TUI's
        // SessionStart so Explore/Talk wait for the new one (CROW-1233 review).
        appState.resetHookStateForAgentRelaunch(sessionID: sessionID)
        return true
    }

    /// Pure policy (CROW-804): only the well-known **primary** Manager session
    /// routes a recreate to `restartManager`, which hard-codes
    /// `AppState.managerSessionID`. Secondary Manager sessions (created via
    /// `createManagerSession`) are also `kind == .manager` but must NOT restart
    /// the primary — they fall through to the rehydrate path. `nonisolated static`
    /// so the branch is unit-testable without a live app.
    nonisolated static func shouldRestartPrimaryManagerOnRecreate(sessionID: UUID) -> Bool {
        sessionID == AppState.managerSessionID
    }

    /// Re-hydrate one persisted terminal's tmux window on app launch. Returns
    /// the (possibly-modified) row with `tmuxBinding.windowIndex` updated to
    /// the freshly-registered window. If tmux is unavailable or registration
    /// fails, the row is returned unchanged and simply won't render this run.
    @MainActor
    private func rehydrateTerminalSurface(_ terminal: SessionTerminal, trackReadiness: Bool) -> SessionTerminal {
        guard !TmuxBackend.shared.tmuxBinary.isEmpty else {
            CrowLog.info("[SessionService] tmux not configured this run — terminal \(terminal.id) will not render")
            return terminal
        }

        // #330: the tmux server now outlives the app, so on relaunch the
        // window from last time is (usually) still live with its Claude TUI
        // running. Re-attach to it rather than spawning a fresh window.
        if let binding = terminal.tmuxBinding {
            do {
                // trackReadiness:false so adoptTerminal does NOT re-fire the
                // sentinel's `.shellReady` — otherwise wireTerminalReadiness
                // would drive launchClaude and paste a *second* `claude
                // --continue` into a pane where Claude is already running.
                // CROW-1539: adopt only takes a window tagged with this
                // terminal's id; a saved index holding someone else's (or an
                // untagged) window throws, and we fall through to a fresh
                // register below. The returned binding is the verified one.
                let verified = try TmuxBackend.shared.adoptTerminal(
                    id: terminal.id, binding: binding, trackReadiness: false)
                var adopted = terminal
                adopted.tmuxBinding = verified
                // Adopted windows were born under whatever conf was live at the
                // time, and `alternate-screen` is a per-WINDOW option that a
                // `source-file` reload does NOT retrofit. Re-apply the agent
                // scroll model here so a window predating ADR-0013 stops
                // accumulating duplicate-frame sediment once its agent next
                // enters the alt screen. Idempotent and best-effort — no live
                // agent is interrupted, so an already-running agent keeps its
                // current buffer until it restarts (the ⚠ Recreate affordance
                // remains the immediate manual path).
                let session = appState.sessions.first(where: { $0.id == terminal.sessionID })
                if terminal.isAgentSurface(session: session) {
                    TmuxBackend.shared.enableAlternateScreen(id: terminal.id)
                    // history-limit is frozen at birth. CROW-1008 clamped
                    // inline agents to 0; CROW-1010 retracted that (Cursor's
                    // transcript is real scrollback). A leftover 0-limit
                    // window fails the history floor and is badged ⚠ Recreate.
                }
                // The window survived the prior quit → Claude is already up.
                // Belt-and-suspenders against any other readiness path: drop
                // the terminal from autoLaunchTerminals (also stops the
                // didBecomeActive re-arm) and mark readiness terminal so
                // launchClaude's `== .shellReady` guard can never fire.
                appState.autoLaunchTerminals.remove(terminal.id)
                // Defensive: a brand-new terminal's deferred launch must not
                // survive into an adopt (#408). In-memory only, so normally
                // empty at launch — clear anyway to be safe.
                appState.pendingLaunchCommands.removeValue(forKey: terminal.id)
                if appState.terminalReadiness[terminal.id] != nil {
                    appState.terminalReadiness[terminal.id] = .agentLaunched
                }
                // Adoption skips launchClaude, so re-apply its two UI-affecting
                // side effects here (#367). Gate on trackReadiness — true only for
                // managed work terminals, exactly the set launchClaude handles —
                // so the Manager (whose RC is seeded beforehand by
                // `refreshManagerLaunchCommands`, CROW-1538) is untouched.
                if trackReadiness {
                    // Re-write the adopted session's OWN hook config so its hooks
                    // still route back to the correct session if the config was
                    // lost. Resolve the session's agent writer rather than
                    // hardcoding `ClaudeHookConfigWriter`: for a Grok session that
                    // would plant `.claude/settings.local.json`, which Grok
                    // compat-loads alongside its own `.grok/hooks/crow.json` — every
                    // event then double-fires, reverting
                    // `stripPriorCompatHooksForGrokHandoff` on the next warm crowd
                    // restart (#861 review r10). Every writer this now reaches is
                    // per-worktree and session-scoped (Cursor `.cursor/hooks.json`,
                    // OpenCode `.opencode/plugins/crow-hooks.js`, Grok
                    // `.grok/hooks/crow.json`, Antigravity `.agents/hooks.json`) or a
                    // literal no-op (Codex — its config is global, installed once at
                    // boot), so the widened write rewrites each session's own config
                    // with its own UUID — the repair, not a new risk. It also fixes
                    // an adopted Cursor/OpenCode/Antigravity session whose own config
                    // was lost, which the Claude-hardcoded version silently skipped.
                    if let crowPath = ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot()),
                       let worktree = appState.primaryWorktree(for: terminal.sessionID),
                       let session = appState.sessions.first(where: { $0.id == terminal.sessionID }),
                       let agent = AgentRegistry.shared.agent(for: session.agentKind) {
                        do {
                            try agent.hookConfigWriter.writeHookConfig(
                                worktreePath: worktree.worktreePath,
                                sessionID: terminal.sessionID,
                                crowPath: crowPath
                            )
                        } catch {
                            CrowLog.info("[SessionService] adopt: hook config rewrite failed for \(terminal.sessionID): \(error.localizedDescription)")
                        }
                    }
                    // Re-seed the RemoteControl badge for adopted --rc terminals.
                    if appState.remoteControlEnabled {
                        appState.remoteControlActiveTerminals.insert(terminal.id)
                    }
                    // Emulate the SessionStart(source: resume) hook that pre-#330
                    // relaunch fired (via re-running `claude --continue`), which set
                    // activityState to .done — so an adopted, idle-at-the-prompt Claude
                    // shows the "done" green card like it used to (#367). A persisted
                    // in-progress state (working/waiting) was already restored in
                    // hydrateState and is more specific, so only fill in .done when
                    // nothing meaningful was restored (still the .idle default).
                    let hookState = appState.hookState(for: terminal.sessionID)
                    if hookState.activityState == .idle {
                        hookState.activityState = .done
                    }
                }
                // Persisted only if verification moved it (index or id).
                return adopted
            } catch {
                CrowLog.info("[SessionService] tmux adopt failed (\(error)) for \(terminal.id); creating a fresh window")
            }
        }

        // No prior binding, or adoption failed (post-reboot clean slate, the
        // window was closed, or a legacy per-PID socketPath that no longer
        // matches the stable socket). Create a fresh window as before.
        do {
            let session = appState.sessions.first(where: { $0.id == terminal.sessionID })
            // CROW-1407: a routed Codex Manager's stored command is key-free;
            // its key export is typed ahead of it here, never persisted.
            let pasteText = terminal.command.map {
                owner.codexGatewayKeyPrefix(sessionID: terminal.sessionID, command: $0) + $0
            }
            let binding = try TmuxBackend.shared.registerTerminal(
                id: terminal.id,
                name: terminal.name,
                cwd: terminal.cwd,
                command: pasteText,
                trackReadiness: trackReadiness,
                agentKind: session?.agentKind,
                agentSurface: terminal.isAgentSurface(session: session),
                usesAlternateScreen: AgentRegistry.shared.usesAlternateScreen(for: session?.agentKind),
                extraEnv: Self.artifactsEnv(sessionID: terminal.sessionID, devRoot: owner.managerDevRoot())
            )
            var updated = terminal
            updated.tmuxBinding = binding
            // CROW-1410 / CROW-1527: a rebuilt Manager gets the startup checks.
            owner.armAgentStartupChecks(terminalID: terminal.id, command: terminal.command)
            return updated
        } catch {
            CrowLog.info("[SessionService] tmux re-register failed on hydrate (\(error)) for \(terminal.id); terminal will not render this run")
            return terminal
        }
    }

    /// Bridge tmux readiness callbacks to `AppState.terminalReadiness`.
    ///
    /// tmux-backed terminals report readiness via SentinelWaiter. We funnel
    /// that into the `TerminalReadiness` state machine so downstream consumers
    /// (launchClaude) work without backend-specific branches. The tmux backend
    /// skips the `.surfaceCreated` intermediate state — its window is created
    /// synchronously by registerTerminal — so we go straight to `.shellReady`.
    /// Env handed to every session terminal so agents (and the crow-show-image
    /// skill) know where to drop images and videos for Crow's viewer, without
    /// guessing the path or the session id (CROW-593, #1592). Shares `ArtifactPaths` with the
    /// daemon that serves them, so write path == serve path.
    ///
    /// A shared job's fresh Manager (#1709) also gets `CROW_JOB_STATE_DIR`,
    /// the run's state directory in that Manager's folder under `devRoot`,
    /// which exists exactly for those sessions.
    nonisolated static func artifactsEnv(sessionID: UUID, devRoot: String? = nil) -> [String: String] {
        [
            "CROW_ARTIFACTS_DIR": ArtifactPaths.dir(sessionID: sessionID).path,
            "CROW_SESSION_ID": sessionID.uuidString,
        ].merging(JobStatePaths.environment(sessionID: sessionID, devRoot: devRoot)) { mine, _ in mine }
    }

    public func wireTerminalReadiness() {
        CrowLog.info("[SessionService] wireTerminalReadiness — setting tmux readiness callback")
        TmuxBackend.shared.onReadinessChanged = { [weak self] terminalID, readiness in
            guard let self else { return }
            guard let currentState = self.appState.terminalReadiness[terminalID] else { return }
            CrowLog.info("[SessionService] tmux readiness: terminal=\(terminalID), state=\(readiness), current=\(currentState)")
            if readiness == .shellReady, currentState < .shellReady {
                self.appState.terminalReadiness[terminalID] = .shellReady
                // Brand-new managed terminals created via `new-terminal --command`
                // hold their launch in `pendingLaunchCommands` and paste it HERE,
                // now that the shell's line editor is live — the race-free
                // replacement for setup.sh's old `sleep 3` + `crow send` (#408).
                // Restored/recovered terminals have no pending command and fall
                // through to `launchAgent` (rebuild via autoLaunchCommand).
                switch SessionSurfaceController.resolveLaunch(pending: self.appState.pendingLaunchCommands[terminalID]) {
                case .pastePending(let command):
                    self.owner.pasteDeferredLaunch(terminalID: terminalID, command: command)
                case .launchAgent:
                    self.owner.launchAgent(terminalID: terminalID)
                }
            } else if readiness == .timedOut, currentState < .shellReady {
                // First-prompt watch expired. Do NOT advance to .shellReady or
                // auto-paste — the shell may still be starting and a paste now
                // can land in a pane without a live line editor. The UI shows
                // a Retry affordance; `didBecomeActive` also re-arms us
                // automatically when the app returns to the foreground.
                self.appState.terminalReadiness[terminalID] = .timedOut
            }
            self.clearCrashRecoveryFlagIfSettled()
        }
    }

    /// End the "tmux server crashed — reconnecting…" state once every tracked
    /// terminal has settled (reached `.shellReady`/beyond, or `.timedOut` —
    /// which then shows the normal Retry overlay in its crash flavor) (#588).
    @MainActor
    private func clearCrashRecoveryFlagIfSettled() {
        guard appState.tmuxCrashRecovering else { return }
        let stillPending = appState.terminalReadiness.values.contains {
            $0 == .uninitialized || $0 == .surfaceCreated
        }
        if !stillPending {
            appState.tmuxCrashRecovering = false
            crashRecoveryClearFallback?.cancel()
            crashRecoveryClearFallback = nil
        }
    }

    /// What the `.shellReady` handler should do for a managed terminal. Pure
    /// so the brand-new-vs-restored branch is unit-testable without tmux or a
    /// live AppState (#408).
    enum LaunchAction: Equatable {
        /// Brand-new terminal launched via `new-terminal --command`: paste the
        /// stored command now that the shell is ready.
        case pastePending(String)
        /// Restored/recovered terminal: rebuild the command via the agent's
        /// `autoLaunchCommand` (the existing `launchAgent` path).
        case launchAgent
    }

    nonisolated static func resolveLaunch(pending: String?) -> LaunchAction {
        if let pending, !pending.isEmpty { return .pastePending(pending) }
        return .launchAgent
    }

    /// Re-arm the tmux readiness watch for a terminal whose first attempt
    /// timed out. Reverts AppState back to `.surfaceCreated` so the UI
    /// transitions out of the Retry overlay, and starts a longer-budget
    /// watch on the backend. Leaves the terminal in `autoLaunchTerminals`
    /// so a successful sentinel fire still triggers `launchAgent`.
    public func retryReadiness(terminalID: UUID) {
        guard let current = appState.terminalReadiness[terminalID] else { return }
        guard current == .timedOut || current < .shellReady else { return }
        appState.terminalReadiness[terminalID] = .surfaceCreated
        TmuxBackend.shared.retryReadinessWatch(id: terminalID)
    }

    /// Capture a stage-by-stage diagnostic bundle for `terminalID` (wrapper
    /// log, pane capture, ps tree, sentinel state) and copy it to the
    /// clipboard so a teammate hitting the .timedOut state can paste it
    /// into a comment without screenshot-archaeology (issue #256).
    public func copyDiagnostics(terminalID: UUID) {
        let bundle = TmuxBackend.shared.captureDiagnostics(id: terminalID)
        hostBridge.copyToClipboard(bundle)
        CrowLog.info("[SessionService] copied tmux diagnostics for terminal=\(terminalID) bytes=\(bundle.utf8.count)")
    }

    /// Reap leaked orphan cockpit windows once at launch — bare-shell windows
    /// that no persisted terminal references (#408). The keep-set is built from
    /// the persisted terminals' window bindings; `reapUnboundCockpitWindows`
    /// additionally unions the in-memory bindings, so a window adopted or freshly
    /// registered this run is never reaped. Call AFTER the async per-terminal
    /// rehydration has settled. Safe: never reaps a window running an agent.
    @MainActor
    public func reapOrphanedCockpitWindows() {
        let keep = Set(appState.terminals.values.flatMap { $0 }.compactMap { $0.tmuxBinding?.windowIndex })
        let n = TmuxBackend.shared.reapUnboundCockpitWindows(keepWindowIndices: keep)
        if n > 0 { CrowLog.info("[SessionService] reaped \(n) orphaned cockpit window(s) at launch (#408)") }
    }

    /// Reconcile persisted terminals ↔ live cockpit tmux windows (CROW-581).
    /// (1) Prune terminal records whose bound tmux window is gone — from BOTH
    ///     `appState` and the store, else the store-reload poll resurrects a
    ///     terminal the user can't attach to. (2) Reap orphaned cockpit windows
    ///     that no terminal references (targeted-auto: forgotten bare shells +
    ///     recognized agent windows after a one-pass grace, never a Manager).
    /// Idempotent; meant to run at takeover and on a periodic tick. crowd owns
    /// this because the desktop app is now a client (ADR 0007).
    ///
    /// "Gone" is decided by owner tag, not index (CROW-1539): a record whose
    /// window died is dead even when another window has since taken its index.
    /// See `TmuxBackend.terminalRecordIsAlive` for the pre-tagging rule.
    @MainActor
    public func reconcileTerminalSurfaces() {
        guard let windows = TmuxBackend.shared.liveCockpitWindowIdentities(),
              !windows.isEmpty else { return }   // tmux read failed → don't prune blindly
        // Mid crash recovery the server is new and the rebuild tasks are still
        // re-registering; a record not yet re-tagged is not dead (#588).
        guard !appState.tmuxCrashRecovering else { return }

        // (1) Prune dead terminal records.
        var deadIDs: [UUID] = []
        for (sessionID, terminals) in appState.terminals {
            var alive: [SessionTerminal] = []
            for t in terminals {
                if let binding = t.tmuxBinding,
                   !TmuxBackend.terminalRecordIsAlive(terminalID: t.id, binding: binding, in: windows) {
                    deadIDs.append(t.id)
                } else {
                    alive.append(t)
                }
            }
            if alive.count != terminals.count {
                appState.terminals[sessionID] = alive.isEmpty ? nil : alive
            }
        }
        if !deadIDs.isEmpty {
            let dead = Set(deadIDs)
            store.mutate { $0.terminals.removeAll { dead.contains($0.id) } }
            CrowLog.info("[SessionService] pruned \(deadIDs.count) dead terminal record(s) (CROW-581)")
        }

        // (2) Reap orphaned cockpit windows. Agent window names are exactly what
        // `new-terminal` pins on managed agent windows, so orphaned agents are
        // identified positively and the anchor/infra is never touched.
        let keep = Set(appState.terminals.values.flatMap { $0 }.compactMap { $0.tmuxBinding?.windowIndex })
        // Derive the agent-window-name set from the registry (windows are pinned
        // with the agent's `displayName` — `registerTerminal` → `newWindow(name:)`,
        // and on handoff `target.displayName`), unioned with the registration-
        // independent `CrowAttribution.allKnownDisplayNames`. The union keeps both
        // properties (#861 review r9-r10): registry covers any downstream-only kind
        // not in the static table, and the static table still matches a built-in
        // kind whose binary later stopped resolving (uninstalled / mid-upgrade /
        // shim dir dropped from the login-shell PATH) — whose orphaned pane the
        // registry alone would miss. No per-kind edit here either way; mirrors the
        // cross-agent cleanup loop in `writeManagerHookConfig`.
        let agentNames = CrowAttribution.allKnownDisplayNames
            .union(AgentRegistry.shared.allAgents().map(\.displayName))
        TmuxBackend.shared.reconcileOrphanWindows(keepWindowIndices: keep, agentWindowNames: agentNames)
    }

    /// Re-arm any tmux readiness watches that have stalled while the app
    /// was backgrounded. Called from `NSApplication.didBecomeActiveNotification`
    /// so a user who returns to a long-idle app doesn't have to click
    /// Retry on every review session.
    public func reArmStuckReadinessWatches() {
        for (terminalID, state) in appState.terminalReadiness {
            guard appState.autoLaunchTerminals.contains(terminalID) else { continue }
            guard state == .timedOut else { continue }
            CrowLog.info("[SessionService] re-arming stuck tmux readiness watch for terminal=\(terminalID)")
            retryReadiness(terminalID: terminalID)
        }
    }

    /// Tear down the tmux server and rebuild every terminal surface from
    /// scratch. Manual recovery for a wedged/leaked cockpit session (#375):
    /// kills the server — every pane's claude included — then re-registers a
    /// fresh window and relaunches claude for every persisted terminal across
    /// all sessions (Manager via a command `rebuildAllSurfaces` rebuilds from
    /// the session first, CROW-1538; work sessions via `claude --continue`). The destructive teardown is guarded by a
    /// confirmation alert in `AppDelegate.restartTmuxServer`.
    @MainActor
    public func restartTmuxServer() {
        CrowLog.info("[CrowTelemetry tmux:server_restart_by_user]")
        // A manual restart supersedes any in-flight crash recovery — clear the
        // flag so the crash overlay doesn't linger over the user-driven rebuild.
        appState.tmuxCrashRecovering = false
        recycleTmuxServerAndRebuild()
    }

    /// Shared server-recycle routine: tear down the tmux server and rebuild
    /// every terminal surface + agent from scratch. Used by the manual menu
    /// path (`restartTmuxServer`) and crash auto-recovery (#588).
    @MainActor
    private func recycleTmuxServerAndRebuild() {
        let savedSelection = appState.selectedSessionID
        let savedActive = appState.activeTerminalID

        // kill-server + unlink scratch/sentinel files. The first registerTerminal
        // in rebuildAllSurfaces lazily recreates the controller + cockpit session
        // via ensureRunningServer, so no explicit reconfigure is needed.
        TmuxBackend.shared.shutdown(killServer: true)

        rebuildAllSurfaces(forceRegister: true)

        // A full server restart relaunches a fresh Manager agent, so clear any
        // showing exit banner — mirrors `restartManager` (#558). The re-arm's
        // `!managerProcessExited` guard only blocks re-firing, it can't clear a
        // stale flag, so an already-visible banner would otherwise persist over
        // a healthy Manager.
        appState.managerProcessExited = false

        // `shutdown` cancelled the exit monitor and `rebuildAllSurfaces` doesn't
        // route through `ensureManagerSession`, so re-arm it here (#558).
        owner.armManagerExitMonitor()

        // Re-assign selection (even to the same values) to force the UI to
        // re-render and re-attach a fresh tmux client after the rebuild;
        // preserves focus.
        appState.selectedSessionID = savedSelection
        appState.activeTerminalID = savedActive
    }

    // MARK: - tmux crash auto-recovery (#588)

    /// The cockpit attach client exited on its own. Probe the server: dead →
    /// full crash recovery; alive (user detach / client-only death) → just
    /// recreate the attach surface and leave every window running.
    @MainActor
    public func handleCockpitClientExit() {
        guard !appState.tmuxCrashRecovering else { return }
        if TmuxBackend.shared.isRunning {
            CrowLog.info("[CrowTelemetry tmux:cockpit_client_reattach]")
            TmuxBackend.shared.recycleCockpitSurface()
            // Same re-render trick as recycleTmuxServerAndRebuild: a
            // same-value reassignment forces the UI to re-render and re-attach
            // a fresh tmux client.
            let savedSelection = appState.selectedSessionID
            let savedActive = appState.activeTerminalID
            appState.selectedSessionID = savedSelection
            appState.activeTerminalID = savedActive
        } else {
            handleTmuxServerCrash()
        }
    }

    /// The tmux server died mid-run. Automatically re-register every terminal
    /// window and relaunch each session's agent — work/review/job sessions
    /// resume via `claude --continue` (their initial prompt was already
    /// dispatched and is never re-pasted); a terminal still holding its
    /// never-dispatched launch in `pendingLaunchCommands` pastes it exactly
    /// once, as on first creation. No per-session user clicks required (#588).
    @MainActor
    public func handleTmuxServerCrash() {
        guard !appState.tmuxCrashRecovering else { return }
        if let last = lastCrashRecoveryAt, Date().timeIntervalSince(last) < 10 {
            CrowLog.info("[CrowTelemetry tmux:server_crash_recovery_debounced]")
            return
        }
        lastCrashRecoveryAt = Date()
        CrowLog.info("[CrowTelemetry tmux:server_crash_autorecovery]")
        // Set the flag BEFORE shutdown: the subprocess waits inside the rebuild
        // pump the main run loop, so a re-entrant crash signal during recovery
        // must find the guard already up.
        appState.tmuxCrashRecovering = true
        recycleTmuxServerAndRebuild()

        // Belt-and-braces: if no readiness callback ever settles the flag
        // (nothing was re-registered), don't leave the crash overlay up forever.
        crashRecoveryClearFallback?.cancel()
        crashRecoveryClearFallback = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120 * 1_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.appState.tmuxCrashRecovering {
                CrowLog.info("[CrowTelemetry tmux:server_crash_recovery_timeout]")
                self.appState.tmuxCrashRecovering = false
            }
        }
    }
}

// MARK: - SessionService facades (CROW-1113)

extension SessionService {
    public func hydrateState() { surfaces.hydrateState() }
    public func adoptExistingSurfaces() { surfaces.adoptExistingSurfaces() }
    public func rebuildAllSurfaces(forceRegister: Bool = false) {
        surfaces.rebuildAllSurfaces(forceRegister: forceRegister)
    }

    @discardableResult
    public func takeOverTerminalSurfaces() -> Bool { surfaces.takeOverTerminalSurfaces() }

    @discardableResult
    public func recreateTerminalSurface(sessionID: UUID, terminalID: UUID, devRoot: String) -> Bool {
        surfaces.recreateTerminalSurface(sessionID: sessionID, terminalID: terminalID, devRoot: devRoot)
    }

    public func wireTerminalReadiness() { surfaces.wireTerminalReadiness() }
    public func retryReadiness(terminalID: UUID) { surfaces.retryReadiness(terminalID: terminalID) }
    public func copyDiagnostics(terminalID: UUID) { surfaces.copyDiagnostics(terminalID: terminalID) }
    public func reapOrphanedCockpitWindows() { surfaces.reapOrphanedCockpitWindows() }
    public func reconcileTerminalSurfaces() { surfaces.reconcileTerminalSurfaces() }
    public func reArmStuckReadinessWatches() { surfaces.reArmStuckReadinessWatches() }
    public func restartTmuxServer() { surfaces.restartTmuxServer() }
    public func handleCockpitClientExit() { surfaces.handleCockpitClientExit() }
    public func handleTmuxServerCrash() { surfaces.handleTmuxServerCrash() }

    /// Pure takeover policy (see `SessionSurfaceController.shouldRecreateSurfacesOnTakeover`).
    nonisolated static func shouldRecreateSurfacesOnTakeover(cockpitSessionIsLive: Bool) -> Bool {
        SessionSurfaceController.shouldRecreateSurfacesOnTakeover(cockpitSessionIsLive: cockpitSessionIsLive)
    }

    /// Pure recreate policy (see `SessionSurfaceController.shouldRestartPrimaryManagerOnRecreate`).
    nonisolated static func shouldRestartPrimaryManagerOnRecreate(sessionID: UUID) -> Bool {
        SessionSurfaceController.shouldRestartPrimaryManagerOnRecreate(sessionID: sessionID)
    }

    /// Env handed to every session terminal (see `SessionSurfaceController.artifactsEnv`).
    nonisolated static func artifactsEnv(sessionID: UUID, devRoot: String? = nil) -> [String: String] {
        SessionSurfaceController.artifactsEnv(sessionID: sessionID, devRoot: devRoot)
    }
}
