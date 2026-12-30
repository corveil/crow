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

/// Agent launch (CROW-1113), extracted from `SessionService`. Owns the one
/// pre-launch worktree gate (`prepareWorktreeForAgentLaunch`: review-clone
/// strip → folder-trust seed → main-clone hook reconcile), the deferred paste
/// for brand-new managed terminals (#408), and `launchAgent` (the restored /
/// recovered auto-launch). Behavior-preserving: the launch-command shape, the
/// strip/seed/reconcile order, and the gateway/OTEL gating are unchanged.
/// Reaches `appState`, the shared **injected** `JSONStore`, and the Manager /
/// review-strip collaborators through an unowned back-reference (ADR 0012 /
/// #728). The gate helpers + `HookOwnership` + `launchAgent` stay on
/// `SessionService` as facades so EngineRouter, tests, and the other launch
/// paths call them unchanged.
///
/// **The call sites of `SessionService.prepareWorktreeForAgentLaunch` ARE the
/// answer to "how many launch paths open a review clone"** — `rg
/// prepareWorktreeForAgentLaunch`, never a hand-maintained count.
@MainActor
final class AgentLaunchController {
    unowned let owner: SessionService
    private var appState: AppState { owner.appState }
    private var store: JSONStore { owner.store }
    private var telemetryPort: UInt16? { owner.telemetryPort }

    init(owner: SessionService) { self.owner = owner }

    /// Paste the deferred agent-launch command for a brand-new managed terminal
    /// now that its shell's line editor is live (#408). Consumes BOTH the
    /// pending command and the `autoLaunchTerminals` membership so `launchAgent`
    /// can never also fire (e.g. a later spurious `.shellReady` after adopt),
    /// preventing a double launch.
    func pasteDeferredLaunch(terminalID: UUID, command: String) {
        guard appState.pendingLaunchCommands.removeValue(forKey: terminalID) != nil else { return }
        appState.autoLaunchTerminals.remove(terminalID)

        guard let sessionID = appState.terminals.first(where: { _, terminals in
            terminals.contains(where: { $0.id == terminalID })
        })?.key,
              let routedTerminal = appState.terminals[sessionID]?.first(where: { $0.id == terminalID }) else {
            CrowLog.info("[SessionService] pasteDeferredLaunch: no terminal record for \(terminalID); cannot send")
            return
        }

        if let session = appState.sessions.first(where: { $0.id == sessionID }),
           !appState.isReadyToLaunchAgent(session) {
            refuseWorkSessionLaunch(terminalID: terminalID, sessionID: sessionID, session: session)
            return
        }

        // Apply the same prep the legacy `crow send` path got from the `send`
        // RPC (hook config + OTEL env vars) so hooks route back to this session
        // and Claude telemetry is exported — via the shared helper so the two
        // launch paths never drift.
        var text = command
        var launchedKind: AgentKind?
        if let session = appState.sessions.first(where: { $0.id == sessionID }),
           let agent = AgentRegistry.shared.agent(for: session.agentKind) {
            let worktreePath = appState.primaryWorktree(for: sessionID)?.worktreePath
            let crowPath = ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())
            // Strip a Grok `.review` clone's committed config, then pre-seed folder
            // trust — both via the one shared gate (#861 review r11/r14, unified r17).
            // A brand-new managed terminal from `crow new-terminal --command` — how
            // `/crow-workspace` creates `.work` sessions, and how a `.review` clone can
            // be (re)opened in Grok — dispatches here, not through `launchAgent`. Must
            // precede `prepareAgentLaunchText` below, which (re)writes Crow's own clean
            // `.grok/hooks/crow.json`. The strip is a no-op unless this is a Grok
            // `.review` clone; the seed a no-op for `.review` or a trustless agent.
            if let worktreePath {
                Self.prepareWorktreeForAgentLaunch(
                    agentKind: session.agentKind,
                    sessionKind: session.kind,
                    sessionID: sessionID,
                    worktreePath: worktreePath,
                    ownership: HookOwnership.snapshot(appState, crowPath: crowPath))
            }
            let prepared = AgentLaunch.prepareAgentLaunchText(
                command: command,
                agent: agent,
                sessionID: sessionID,
                worktreePath: worktreePath,
                crowPath: crowPath,
                telemetryPort: telemetryPort
            )
            text = prepared.text
            if prepared.didLaunch { launchedKind = agent.kind }
        }
        // CROW-1407: a routed Codex command — from `setup.sh`'s `--command`, a
        // handoff, or a Codex Manager's explore seed — needs its gateway key
        // exported first. Added here, at paste time, so the key never rides in
        // `crow new-terminal`'s argv or in `pendingLaunchCommands`.
        text = owner.codexGatewayKeyPrefix(sessionID: sessionID, command: text) + text
        // Ensure a trailing newline so TmuxBackend.sendText delivers Enter.
        TerminalRouter.send(routedTerminal, text: text.hasSuffix("\n") ? text : text + "\n")
        if let launchedKind {
            owner.recordLaunchedGateway(
                sessionID: sessionID, agentKind: launchedKind, launchText: command, cwd: routedTerminal.cwd)
            owner.recordLaunchedAgentKind(launchedKind, terminalID: terminalID, sessionID: sessionID)
            // `agent_state` reads `starting` until this agent's first hook (CROW-1475).
            appState.noteAgentLaunch(sessionID: sessionID)
        }
        appState.terminalReadiness[terminalID] = .agentLaunched
        // CROW-1410: answer Codex's model-migration screen if it comes up.
        // CROW-1527: warn when a Claude auto-mode launch blocks outside reads.
        owner.armAgentStartupChecks(terminalID: terminalID, command: command)
    }

    /// Surface a refused `.work` launch in the pane instead of starting the
    /// agent with no Crow worktree row (CROW-1218). Parks readiness so the
    /// deferred-launch loop doesn't keep retrying; recovery is `add-worktree`
    /// then Retry / recreate (infer-from-cwd is a sibling ticket).
    private func refuseWorkSessionLaunch(terminalID: UUID, sessionID: UUID, session: Session) {
        CrowLog.info("[SessionService] refusing to launch work session \(sessionID.uuidString) (\(session.name)): no registered worktree with a branch")
        if let routedTerminal = appState.terminals[sessionID]?.first(where: { $0.id == terminalID }) {
            let msg = "echo '⚠️  Crow: refusing to launch this work session — no registered worktree with a branch. Run crow add-worktree --session \(sessionID.uuidString) --repo … --path <worktree> --branch <branch>, then Retry.'\n"
            TerminalRouter.send(routedTerminal, text: msg)
        }
        appState.terminalReadiness[terminalID] = .agentLaunched
    }

    /// Whether to pre-seed the agent's folder-trust store for a launch of
    /// `agentKind` on a `sessionKind` worktree. Pure so the gate is testable
    /// without touching the user's real global trust files.
    ///
    /// Claude seeds unconditionally (its trust file is the only gate; CROW-600).
    /// Codex (#830) and Grok (#859) seed too — but **never a `.review` clone**: its
    /// tree is `gh repo clone` output at the PR author's head, so trusting it would
    /// arm a committed `.codex`/`.grok` hook on launch. Review falls back to the
    /// agent's own trust prompt (the human-gated path), and `prepareReviewClone`
    /// strips committed agent config as defense-in-depth. Cursor/OpenCode/
    /// Antigravity have no folder-trust store *this seeder can write*, so they
    /// never seed here — note that does **not** mean Cursor launches untrusted: it
    /// trusts per-launch via the `--trust` flag (`CursorLaunchArgs.trustSuffix`),
    /// on every kind including `.review` (CROW-954), which is why its review clones
    /// are stripped on every launch path rather than gated by a dialog.
    nonisolated static func shouldSeedFolderTrust(
        agentKind: AgentKind, sessionKind: SessionKind) -> Bool {
        switch agentKind {
        case .claudeCode: return true
        case .codex, .grok: return sessionKind != .review
        default: return false
        }
    }

    /// Whether `agentKind` compat-loads Crow's `.claude/settings.local.json` — i.e.
    /// its `env` (which can hold the gateway `Authorization: Bearer`) and `hooks`
    /// run under that harness. Grok and Codex read Claude's project settings for
    /// compatibility; Cursor/OpenCode/Antigravity do not read that file at all.
    ///
    /// Gates the *gateway-env clear* on a non-Claude launch (#861 review r18,
    /// Yellow 2): a compat-loader must have any prior Claude bearer cleared, but
    /// clearing it for a non-reader would be a pure rewrite of a file it never
    /// reads — per-launch churn `Scaffolder` deliberately avoids, and (if the user
    /// hand-edited the file into invalid JSON) a silent overwrite that drops their
    /// `permissions.allow`. Claude itself takes the *write* arm, not the clear arm,
    /// so it's intentionally not listed here. A future compat-loading harness is a
    /// one-line addition.
    nonisolated static func readsClaudeCompatSettings(_ agentKind: AgentKind) -> Bool {
        switch agentKind {
        case .grok, .codex: return true
        default: return false
        }
    }

    /// The AppState facts `ClaudeHookRepair.reconcileMainClone` needs, captured
    /// as values so the reconciliation needs no actor of its own.
    ///
    /// That is what lets the **reaper** run it inside `Task.detached`
    /// (`performDiskCleanup`). The **launch** path deliberately runs it inline on
    /// the MainActor instead — see `reconcileMainCloneHooks` for why detaching
    /// there would race the launch it protects.
    struct HookOwnership: Sendable {
        /// The binary to write into repaired commands. `nil` means nothing can
        /// be repaired, so a foreign block is stripped instead — which still
        /// stops the hook errors.
        let crowPath: String?
        let liveSessionIDs: Set<UUID>
        /// `standardizingPath`-normalized worktree path → owning session.
        let sessionByWorktreePath: [String: UUID]

        /// No binary, no sessions — every directory reads as unowned. For tests
        /// exercising the *other* steps of the launch gate, and as the safe
        /// value when there is nothing to snapshot. Deliberately not a default
        /// argument on `prepareWorktreeForAgentLaunch`: a default is how a new
        /// launch path silently skips reconciliation.
        static let empty = HookOwnership(
            crowPath: nil, liveSessionIDs: [], sessionByWorktreePath: [:])

        @MainActor
        static func snapshot(_ appState: AppState, crowPath: String?) -> HookOwnership {
            HookOwnership(
                crowPath: crowPath,
                liveSessionIDs: Set(appState.sessions.map(\.id)),
                // `uniquingKeysWith`, not `uniqueKeysWithValues`: the latter
                // traps on duplicate keys, and two rows sharing a worktree path
                // is reachable through orphan recovery. Matches
                // `LaunchScaffold.repairStaleHooks`.
                sessionByWorktreePath: Dictionary(
                    appState.worktrees.values.flatMap { $0 }.map {
                        (($0.worktreePath as NSString).standardizingPath, $0.sessionID)
                    },
                    uniquingKeysWith: { first, _ in first }))
        }

        /// The same snapshot with one session treated as already gone — what the
        /// retention reaper needs, since it runs while the session is still in
        /// `AppState`.
        func excluding(sessionID: UUID) -> HookOwnership {
            HookOwnership(
                crowPath: crowPath,
                liveSessionIDs: liveSessionIDs.subtracting([sessionID]),
                sessionByWorktreePath: sessionByWorktreePath.filter { $0.value != sessionID })
        }
    }

    /// Whether a launch hides Crow's `.claude/settings.local.json` writes from
    /// git when the repo tracks that file (CROW-1785). Work and job sessions
    /// commit and get auto-rebased; a review clone does neither, and a
    /// Manager runs in the dev root, which isn't a checkout.
    nonisolated static func shouldProtectTrackedLocalSettings(sessionKind: SessionKind) -> Bool {
        switch sessionKind {
        case .work, .job: return true
        case .review, .manager: return false
        }
    }

    /// Step 4 of the launch gate (CROW-1785): when the repo tracks
    /// `.claude/settings.local.json`, set its `skip-worktree` bit so Crow's
    /// writes can't block auto-rebase or ride along in an agent's `git add -A`.
    /// Returns what it found, for tests; `nil` when the session kind is exempt.
    @discardableResult
    nonisolated static func protectTrackedLocalSettingsIfNeeded(
        sessionKind: SessionKind, worktreePath: String
    ) -> TrackedLocalSettings.Status? {
        guard shouldProtectTrackedLocalSettings(sessionKind: sessionKind) else { return nil }
        let status = TrackedLocalSettings.protect(worktreePath: worktreePath)
        switch status {
        case .notTracked, .protected(newlySet: false): break
        default:
            CrowLog.info("[SessionService] .claude/settings.local.json in \(worktreePath): \(status)")
        }
        return status
    }

    /// Everything that must be applied to a worktree **before an agent process
    /// opens it**, as ONE gate so no launch path can drift (#861 review r17,
    /// Yellow 1 / Green 1). Four independent, each self-gated steps:
    ///
    ///  1. **Strip** a Grok `.review` clone's committed config (`.grok/`,
    ///     `.cursor/`, `.claude/settings{,.local}.json`, repo-root `.mcp.json`)
    ///     BEFORE any hook rewrite, so a hostile hook restored by the review
    ///     skill's `gh pr checkout` can't fire once the clone is (cascade-)trusted.
    ///     Gated to Grok + `.review` via `shouldStripGrokReviewClone`. Same for an
    ///     Antigravity `.review` clone's `.agents/` and its other config folders
    ///     (`antigravityReviewCloneStripPaths`, `shouldStripAntigravityReviewClone`,
    ///     #902 review Red): `agy` runs committed `.agents/hooks.json` with **no**
    ///     approval gate, Crow seeds no Antigravity trust, and `agy`'s own
    ///     folder-trust prompt never shows on the review's `-p` launch
    ///     (1.4.6, CROW-1428), so the strip is the *only*
    ///     defense — it MUST re-run here, not just at creation, because the review
    ///     skill's `gh pr checkout` (or a head-advancing re-review) restores the
    ///     attacker's hooks from the PR head. Same again for a Cursor `.review`
    ///     clone's `.cursor/` (`shouldStripCursorReviewClone`, CROW-954): now that
    ///     Cursor seeds `--trust` on review, no folder-trust dialog stands behind
    ///     the strip either, so it joins the every-launch set for the same reason.
    ///     And for a Codex `.review` clone's `.codex/` (`shouldStripCodexReviewClone`,
    ///     CROW-1406): a clone a person trusted once stays trusted, so a restored
    ///     `.codex/config.toml` would load on the next resume and could rewrite
    ///     the Auto-review reviewer's policy.
    ///     CROW-960 also re-strips in the review skill (and the re-review prompt)
    ///     immediately after checkout, which closes the *current* session; this
    ///     gate remains the next-process backstop if the agent skips that step.
    ///  2. **Seed** the agent's folder trust (Claude and — via the per-launch
    ///     `--trust` flag, not this step — Cursor on every kind; Codex/Grok on
    ///     everything but `.review`), gated via `shouldSeedFolderTrust`. For
    ///     Codex this also trusts each of Crow's own `.codex/hooks.json` entries
    ///     for `sessionID` (CROW-1381), which is why the gate takes the session.
    ///  3. **Reconcile the main clone's** hook block (#915). A linked worktree
    ///     loads the main clone's `.claude/settings.local.json` in addition to
    ///     its own, so a stale block there breaks hooks and telemetry for every
    ///     session on that repo, and a merely foreign one misattributes their
    ///     events. No-op when `worktreePath` is not a linked worktree. Like the
    ///     other two, it runs **inline on the MainActor** — every step of this
    ///     gate must complete before the caller launches the agent, so none of
    ///     them may be detached (`reconcileMainCloneHooks` documents the cost).
    ///
    ///  4. **Hide Crow's settings writes from git** when the repo tracks
    ///     `.claude/settings.local.json` (CROW-1785): set the file's
    ///     `skip-worktree` bit (`protectTrackedLocalSettingsIfNeeded`). Work and
    ///     job sessions only. Here, not only at `add-worktree`, so worktrees
    ///     made before it shipped, and a bit a git operation dropped, are covered
    ///     on every launch path, before the agent's first commit. One quick
    ///     `git ls-files` (plus one `update-index` the first time), inline like
    ///     step 3.
    ///
    /// All are no-ops for the agents/kinds/layouts that don't need them, so this
    /// is safe to call from every launch path unconditionally. **The call sites of
    /// this symbol ARE the answer to "how many Grok/Antigravity/Cursor launch paths
    /// open a review clone"** — `rg prepareWorktreeForAgentLaunch`, never a hand-maintained
    /// count (which went stale four rounds running). Today: `pasteDeferredLaunch`,
    /// `launchAgent`, `handoffAgent`, `createManagerTerminal` (seed only — Manager
    /// is never `.review`), and the `send` RPC (`EngineRouter`). `prepareReviewClone`
    /// strips at *clone-creation* time and deliberately does NOT go through here:
    /// it must strip WITHOUT seeding, since the clone is not yet a launch target.
    ///
    /// `ownership` is required rather than defaulted: a default would let a new
    /// launch path silently skip step 3, which is the drift this gate exists to
    /// prevent.
    nonisolated static func prepareWorktreeForAgentLaunch(
        agentKind: AgentKind, sessionKind: SessionKind, sessionID: UUID,
        worktreePath: String, ownership: HookOwnership) {
        if SessionService.shouldStripGrokReviewClone(agentKind: agentKind, sessionKind: sessionKind) {
            SessionService.stripGrokConfigFromReviewClone(clonePath: worktreePath)
        }
        if SessionService.shouldStripAntigravityReviewClone(agentKind: agentKind, sessionKind: sessionKind) {
            SessionService.stripAntigravityConfigFromReviewClone(clonePath: worktreePath)
        }
        if SessionService.shouldStripCursorReviewClone(agentKind: agentKind, sessionKind: sessionKind) {
            SessionService.stripCursorConfigFromReviewClone(clonePath: worktreePath)
        }
        if SessionService.shouldStripMuseReviewClone(agentKind: agentKind, sessionKind: sessionKind) {
            SessionService.stripMuseConfigFromReviewClone(clonePath: worktreePath)
        }
        if SessionService.shouldStripCodexReviewClone(agentKind: agentKind, sessionKind: sessionKind) {
            SessionService.stripCodexConfigFromReviewClone(clonePath: worktreePath)
        }
        seedTrustIfNeeded(
            agentKind: agentKind, sessionKind: sessionKind, sessionID: sessionID,
            worktreePath: worktreePath, crowPath: ownership.crowPath)
        reconcileMainCloneHooks(worktreePath: worktreePath, ownership: ownership)
        protectTrackedLocalSettingsIfNeeded(sessionKind: sessionKind, worktreePath: worktreePath)
    }

    /// Step 3 of the launch gate: clear or repair the main clone's inherited
    /// hook block (#915).
    ///
    /// Runs for every agent kind, not just Claude. The inherited file is
    /// `.claude/settings.local.json` either way, and Grok/Codex read Claude-compat
    /// settings — so a Cursor or Codex session in a worktree is just as exposed to
    /// a stale block in the repo's main clone as a Claude one.
    ///
    /// **Runs inline on the MainActor, by design.** `prepareWorktreeForAgentLaunch`
    /// is synchronous and MainActor-bound, and its callers type the agent's launch
    /// command into the pane in the same block — so the reconcile must finish
    /// first. Detaching it (the reflex for blocking I/O under #892) would let the
    /// agent start while the inherited block is still on disk, which is precisely
    /// the failure this exists to prevent. The I/O is bounded to a single `stat`
    /// for anything that is not a linked worktree and three small reads for one
    /// that is; see `ClaudeHookRepair.reconcileMainClone` for the full accounting.
    nonisolated static func reconcileMainCloneHooks(
        worktreePath: String, ownership: HookOwnership) {
        logMainCloneOutcome(ClaudeHookRepair.reconcileMainClone(
            worktreePath: worktreePath,
            crowPath: ownership.crowPath,
            liveSessionIDs: ownership.liveSessionIDs,
            sessionByWorktreePath: ownership.sessionByWorktreePath))
    }

    /// The same reconciliation for a directory already known to be a main clone
    /// — the retention reaper's entry point, where the worktree that would have
    /// resolved it is being deleted.
    nonisolated static func reconcileMainCloneHooks(
        directory: String, ownership: HookOwnership) {
        logMainCloneOutcome(ClaudeHookRepair.reconcileHookBlock(
            inDirectory: directory,
            crowPath: ownership.crowPath,
            liveSessionIDs: ownership.liveSessionIDs,
            sessionByWorktreePath: ownership.sessionByWorktreePath))
    }

    private nonisolated static func logMainCloneOutcome(
        _ outcome: ClaudeHookRepair.MainCloneOutcome) {
        switch outcome {
        case .notAWorktree, .noBlock, .healthy:
            break  // The common case — stay quiet.
        case .repaired(let dir):
            CrowLog.info("[SessionService] repaired inherited hook block in main clone \(dir)")
        case .stripped(let dir):
            CrowLog.info("[SessionService] stripped inherited hook block from main clone \(dir)")
        case .skipped(let dir):
            CrowLog.info(
                "[SessionService] could not reconcile the hook block in main clone \(dir)"
                + " — sessions in this repo's worktrees may keep emitting hook errors.")
        }
    }

    /// Pre-seed the agent's folder trust for `worktreePath` so an unattended launch
    /// isn't blocked (Claude/Codex) or silently hook-skipped (Grok) on the "trust
    /// this folder?" gate. `nonisolated static` so `prepareWorktreeForAgentLaunch`
    /// (and, through it, the `send` RPC in `EngineRouter`) can reach it off the
    /// MainActor. Callers route through `prepareWorktreeForAgentLaunch`, not here
    /// directly, so the strip can't be forgotten alongside the seed.
    /// Gating lives in `shouldSeedFolderTrust`; a real seed failure is audible.
    ///
    /// Codex also gets per-hook trust for the hooks.json Crow writes for
    /// `sessionID` (CROW-1381): folder trust alone leaves Crow's hooks behind
    /// Codex's "Hooks need review" gate. The hashes come from the registered
    /// writer, so they match its `asyncHooksSupported` setting; with no
    /// `crowPath` there is no hooks.json to trust, and only folder trust is
    /// seeded.
    nonisolated static func seedTrustIfNeeded(
        agentKind: AgentKind, sessionKind: SessionKind, sessionID: UUID,
        worktreePath: String, crowPath: String?) {
        guard Self.shouldSeedFolderTrust(agentKind: agentKind, sessionKind: sessionKind) else { return }
        switch agentKind {
        case .claudeCode:
            ClaudeTrustSeeder.seedTrust(projectPath: worktreePath)
        case .codex:
            var hookHashes: [String: String] = [:]
            if let crowPath,
               let writer = AgentRegistry.shared.agent(for: .codex)?.hookConfigWriter
                as? CodexHookConfigWriter {
                hookHashes = writer.hookTrustHashes(sessionID: sessionID, crowPath: crowPath)
            }
            if case let .failed(msg) = CodexTrustSeeder.seedTrust(
                projectPath: worktreePath, hookHashes: hookHashes) {
                CrowLog.info("[SessionService] Codex trust seed failed for \(worktreePath): \(msg)")
            }
        case .grok:
            if case let .failed(msg) = GrokTrustSeeder.seedTrust(projectPath: worktreePath) {
                CrowLog.info("[SessionService] Grok trust seed failed for \(worktreePath): \(msg)")
            }
        default:
            break
        }
    }

    /// Typed into the pane when the agent that last ran there can't be
    /// launched (CROW-1540). Single-quoted, no backticks: the pane is a shell.
    nonisolated static func unregisteredKindMessage(_ kind: AgentKind) -> String {
        let name = kind.rawValue.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return "echo '⚠️  Crow: this terminal last ran \(name), which is not installed or registered. "
            + "Crow will not start a different agent here. Install it, or start the agent you want by hand.'\n"
    }

    /// Auto-launch the session's coding agent in `terminalID`. Dispatches via
    /// the registered `CodingAgent` for the session's `agentKind`, which
    /// builds both the hook configuration and the launch command.
    public func launchAgent(terminalID: UUID) {
        guard appState.terminalReadiness[terminalID] == .shellReady else { return }
        // Only auto-launch for restored/recovered terminals, not brand-new ones
        guard appState.autoLaunchTerminals.remove(terminalID) != nil else { return }

        // Find the session this terminal belongs to
        guard let sessionID = appState.terminals.first(where: { _, terminals in
            terminals.contains(where: { $0.id == terminalID })
        })?.key,
              let storedSession = appState.sessions.first(where: { $0.id == sessionID }) else { return }

        // CROW-1540: relaunch the agent that actually ran in this pane, not
        // the session's configured kind. A Codex-kind session whose pane ran
        // Claude Code was restarted with `codex resume --last`. A recorded
        // kind that isn't registered is refused, never swapped for another.
        let terminalRow = appState.terminals[sessionID]?.first(where: { $0.id == terminalID })
        // Rule 5: never type into a pane an agent already owns: not a launch,
        // and not the refusal notice below either, whose newline a live agent
        // would submit as a prompt. A warm adopt can see `.shellReady` for a
        // window whose agent survived. Read first, before anything is typed.
        if let terminalRow, let command = owner.paneCommandReader(terminalRow),
           !AgentReadiness.paneIsShell(command) {
            CrowLog.info("[SessionService] launchAgent: terminal \(terminalID) already runs \(command); not typing into it")
            appState.terminalReadiness[terminalID] = .agentLaunched
            return
        }
        let kind = SessionService.relaunchAgentKind(terminal: terminalRow, session: storedSession)
        guard let agent = AgentRegistry.shared.agent(for: kind) else {
            CrowLog.info("[SessionService] launchAgent: \(kind.rawValue) last ran in terminal \(terminalID) but isn't installed; not launching another agent there")
            if let terminalRow {
                owner.paneNoticeSender(terminalRow, Self.unregisteredKindMessage(kind))
            }
            appState.terminalReadiness[terminalID] = .agentLaunched
            return
        }
        // Build hooks, resume and command for the agent that runs here.
        var session = storedSession
        session.agentKind = agent.kind

        guard appState.isReadyToLaunchAgent(session),
              let worktree = appState.primaryWorktree(for: sessionID) else {
            if session.kind == .work {
                refuseWorkSessionLaunch(terminalID: terminalID, sessionID: sessionID, session: session)
            }
            return
        }

        // Strip a Grok `.review` clone's committed config, then pre-seed folder
        // trust — one shared gate so a launch path can't do one without the other
        // (#861 review r11/r17). Strip MUST precede `writeHookConfig` below (which
        // recreates Crow's clean `.grok/hooks/crow.json`): `launchAgent` fires on
        // every warm crowd restart (`hydrateState` re-arms managed review terminals)
        // and via `crow launch-agent`, and the review skill's `gh pr checkout`
        // restores the attacker's `.grok/hooks/*.json` from the PR head, so the
        // creation-time strip alone is not enough. The strip is a no-op unless this
        // is a Grok `.review` clone; the seed a no-op for `.review` / a trustless
        // agent (never `--dangerously-bypass`; Claude CROW-600, Codex #830, Grok #859).
        let crowPath = ClaudeHookConfigWriter.resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())
        Self.prepareWorktreeForAgentLaunch(
            agentKind: agent.kind, sessionKind: session.kind, sessionID: sessionID,
            worktreePath: worktree.worktreePath,
            ownership: HookOwnership.snapshot(appState, crowPath: crowPath))

        // Write/refresh hook config (Claude path). Codex's writer is a
        // no-op — its global config was installed once at app launch.
        if let crowPath {
            do {
                try agent.hookConfigWriter.writeHookConfig(
                    worktreePath: worktree.worktreePath,
                    sessionID: sessionID,
                    crowPath: crowPath
                )
            } catch {
                CrowLog.info("[SessionService] Failed to write hook config for session \(sessionID.uuidString): \(error.localizedDescription)")
            }
        }


        // Resolve and apply the workspace's AI gateway for Claude sessions
        // (CROW-402). Write the resolved env block into the worktree's
        // settings.local.json so manual `claude` re-runs inherit it, and build a
        // launch-line prefix for the initial launch. Always called (resolved or
        // nil) so switching a workspace off its gateway clears the stale env
        // keys. Gated to the Claude agent — the ANTHROPIC_* vars are
        // Claude-specific; the Manager uses `managerGateway` instead.
        var gatewayPrefix = ""
        if agent.kind == .claudeCode {
            let gatewayResolved = owner.workspaceGatewayResolved(for: sessionID)
            ClaudeHookConfigWriter.writeGatewayEnv(
                dirPath: worktree.worktreePath, resolved: gatewayResolved,
                toolEnvScriptPath: owner.toolEnvScriptPath)
            gatewayPrefix = ClaudeLaunchArgs.gatewayEnvPrefix(gatewayResolved)
        } else if Self.readsClaudeCompatSettings(agent.kind) {
            // #861 review r17/r18 (Yellow 2): the gateway `env` block carries the
            // workspace's `ANTHROPIC_*` / `Authorization: Bearer` header, and
            // Grok/Codex compat-load `.claude/settings.local.json` (that's exactly
            // why the review-clone strip deletes it). So on a launch of a
            // compat-loading harness — e.g. a `.work` session first run under Claude,
            // then handed off to Grok, relaunched here — actively CLEAR the env
            // (`resolved: nil`) so a prior Claude launch's bearer can't enter it.
            // Scoped to compat-loaders: Cursor/OpenCode/Antigravity never read this
            // file, so a clear there would be a pure rewrite (churn + a data-loss
            // risk on a user's hand-edited `permissions`). `writeGatewayEnv` rewrites
            // whenever a file exists; it only truly no-ops when none is present.
            ClaudeHookConfigWriter.writeGatewayEnv(
                dirPath: worktree.worktreePath, resolved: nil,
                toolEnvScriptPath: owner.toolEnvScriptPath)
        }
        // Cursor / Grok / Antigravity / Muse worker launching → ensure its global Jira MCP is synced.
        if agent.kind == .cursor {
            owner.syncCursorMCPBridge()
        }
        if agent.kind == .grok {
            owner.syncGrokMCPBridge()
        }
        if agent.kind == .antigravity {
            owner.syncAntigravityMCPBridge()
        }
        if agent.kind == .muse {
            owner.syncMuseMCPBridge()
        }

        let rcEnabled = appState.remoteControlEnabled
        // Jobs are unattended, so opt-in (default-on) auto-permission mode lets
        // their prompts run crow/gh/git without per-call approval. Review
        // sessions get the same default-on treatment via
        // reviewAutoPermissionMode so a kicked-off review runs its prompt flow
        // unattended. Work coder views get auto mode only via the opt-in
        // (default-off) coderViewAutoPermissionMode toggle (#586). The Manager
        // has its own managerAutoPermissionMode path and is unaffected here.
        let autoPermissionMode =
            (session.kind == .job && appState.jobsAutoPermissionMode) ||
            (session.kind == .review && appState.reviewAutoPermissionMode) ||
            (session.kind == .work && appState.coderViewAutoPermissionMode)
        // The agent's autoLaunchCommand mirrors this condition — the initial
        // prompt file is only used on first launch (CROW-224, CROW-317).
        // Compute it here so we know whether to flip `reviewPromptDispatched`
        // (reused as the generic "initial prompt dispatched" gate) after the
        // command goes out.
        let reviewPromptJustDispatched = (session.kind == .review || session.kind == .job)
            && !session.reviewPromptDispatched
        // CROW-1407: a Codex launch routes through the same workspace gateway
        // when that gateway opted Codex in. The overrides go into the command
        // (non-secret); the key export is prepended at send time below.
        let builtCommand: String?
        if let codexAgent = agent as? OpenAICodexAgent {
            builtCommand = codexAgent.autoLaunchCommand(
                session: session,
                worktreePath: worktree.worktreePath,
                remoteControlEnabled: rcEnabled,
                autoPermissionMode: autoPermissionMode,
                telemetryPort: telemetryPort,
                gatewayRoute: owner.codexGatewayRoute(for: session))
        } else {
            builtCommand = agent.autoLaunchCommand(
                session: session,
                worktreePath: worktree.worktreePath,
                remoteControlEnabled: rcEnabled,
                autoPermissionMode: autoPermissionMode,
                telemetryPort: telemetryPort)
        }
        guard let command = builtCommand else {
            CrowLog.info("[SessionService] Agent \(agent.kind.rawValue) could not build a launch command for session \(sessionID.uuidString) (kind=\(String(describing: session.kind)))")
            // Surface the failure where the user is already looking — paste a
            // shell-comment + echo line into the terminal so they aren't stuck
            // staring at an idle prompt wondering why nothing happened (#424).
            if let routedTerminal = appState.terminals[sessionID]?.first(where: { $0.id == terminalID }) {
                let msg = "echo '⚠️  Crow: agent \"\(agent.displayName)\" cannot launch a "
                    + "\(session.kind.rawValue) session. Switch the agent for this action type "
                    + "(Settings → General, or: crow agents set --\(session.kind.rawValue) <kind>) "
                    + "or pick a session kind this agent supports.'\n"
                TerminalRouter.send(routedTerminal, text: msg)
            }
            // Park readiness so the deferred-launch loop doesn't keep retrying.
            appState.terminalReadiness[terminalID] = .agentLaunched
            return
        }
        // Preflight (CROW-439): review/job sessions inline their initial prompt
        // via `ShellLaunchArgs.evalPromptLaunch`. If that file isn't on disk when the
        // shell substitution runs, the agent launches with an empty string and
        // silently idles. Refuse to dispatch and surface the missing path
        // instead so the user sees why nothing happened.
        if reviewPromptJustDispatched,
           let initialPromptFile = SessionService.initialPromptFileName(for: session.kind) {
            let promptPath = (worktree.worktreePath as NSString)
                .appendingPathComponent(initialPromptFile)
            if !FileManager.default.fileExists(atPath: promptPath) {
                CrowLog.info("[SessionService] launchAgent: initial prompt missing at \(promptPath) for session \(sessionID.uuidString); refusing to dispatch")
                if let routedTerminal = appState.terminals[sessionID]?.first(where: { $0.id == terminalID }) {
                    let msg = "echo '⚠️  Crow: \(session.kind.rawValue) prompt missing at \(promptPath); not launching \(agent.displayName).'\n"
                    TerminalRouter.send(routedTerminal, text: msg)
                }
                appState.terminalReadiness[terminalID] = .agentLaunched
                return
            }
        }

        // Route through TerminalRouter so tmux-backed terminals get the text
        // via tmux send-keys. The gateway prefix (empty for non-Claude agents)
        // is prepended here so it composes in front of any OTEL `export … &&`
        // prefix the agent baked into `command` (CROW-402). A routed Codex
        // command gets its key export the same way (CROW-1407) — typed, never
        // argv, never stored.
        if let routedTerminal = appState.terminals[sessionID]?.first(where: { $0.id == terminalID }) {
            let codexKeyPrefix = owner.codexGatewayKeyPrefix(for: session, command: command)
            TerminalRouter.send(routedTerminal, text: gatewayPrefix + codexKeyPrefix + command)
            owner.recordLaunchedGateway(
                sessionID: sessionID, agentKind: agent.kind,
                launchText: gatewayPrefix + command, cwd: worktree.worktreePath)
            owner.recordLaunchedAgentKind(agent.kind, terminalID: terminalID, sessionID: sessionID)
            owner.armAgentStartupChecks(terminalID: terminalID, command: command)
            // `agent_state` reads `starting` until this agent's first hook (CROW-1475).
            appState.noteAgentLaunch(sessionID: sessionID)
        } else {
            CrowLog.info("[SessionService] launchAgent: no terminal record for \(terminalID); cannot send")
        }

        appState.terminalReadiness[terminalID] = .agentLaunched
        if rcEnabled && agent.supportsRemoteControl {
            appState.remoteControlActiveTerminals.insert(terminalID)
        }

        if reviewPromptJustDispatched {
            if let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) {
                appState.sessions[idx].reviewPromptDispatched = true
            }
            store.mutate { data in
                if let idx = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                    data.sessions[idx].reviewPromptDispatched = true
                }
            }
        }
    }
}

// MARK: - SessionService facades (CROW-1113)

extension SessionService {
    /// The AppState facts `ClaudeHookRepair.reconcileMainClone` needs, captured
    /// as values (see `AgentLaunchController.HookOwnership`).
    typealias HookOwnership = AgentLaunchController.HookOwnership

    public func launchAgent(terminalID: UUID) { launch.launchAgent(terminalID: terminalID) }

    func pasteDeferredLaunch(terminalID: UUID, command: String) {
        launch.pasteDeferredLaunch(terminalID: terminalID, command: command)
    }

    /// The one pre-launch worktree gate (see `AgentLaunchController.prepareWorktreeForAgentLaunch`).
    nonisolated static func prepareWorktreeForAgentLaunch(
        agentKind: AgentKind, sessionKind: SessionKind, sessionID: UUID,
        worktreePath: String, ownership: HookOwnership
    ) {
        AgentLaunchController.prepareWorktreeForAgentLaunch(
            agentKind: agentKind, sessionKind: sessionKind, sessionID: sessionID,
            worktreePath: worktreePath, ownership: ownership)
    }

    nonisolated static func shouldSeedFolderTrust(
        agentKind: AgentKind, sessionKind: SessionKind) -> Bool {
        AgentLaunchController.shouldSeedFolderTrust(agentKind: agentKind, sessionKind: sessionKind)
    }

    nonisolated static func readsClaudeCompatSettings(_ agentKind: AgentKind) -> Bool {
        AgentLaunchController.readsClaudeCompatSettings(agentKind)
    }

    nonisolated static func seedTrustIfNeeded(
        agentKind: AgentKind, sessionKind: SessionKind, sessionID: UUID,
        worktreePath: String, crowPath: String?) {
        AgentLaunchController.seedTrustIfNeeded(
            agentKind: agentKind, sessionKind: sessionKind, sessionID: sessionID,
            worktreePath: worktreePath, crowPath: crowPath)
    }

    nonisolated static func reconcileMainCloneHooks(worktreePath: String, ownership: HookOwnership) {
        AgentLaunchController.reconcileMainCloneHooks(worktreePath: worktreePath, ownership: ownership)
    }

    nonisolated static func reconcileMainCloneHooks(directory: String, ownership: HookOwnership) {
        AgentLaunchController.reconcileMainCloneHooks(directory: directory, ownership: ownership)
    }
}
