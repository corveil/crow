import Foundation
import CrowCore

/// `CodingAgent` conformer for the OpenAI Codex CLI. Mirrors the shape of
/// `ClaudeCodeAgent` while honoring Codex's quirks — per-worktree
/// `.codex/hooks.json` with the session UUID baked in (CROW-1060; the daemon
/// re-registers this agent with a `CodexHookConfigWriter(asyncHooksSupported:)`
/// once `CodexVersionProbe` has run) and no `--rc` launch flag (remote driving
/// is the shared `crow send` paste path; see `supportsRemoteControl`).
///
/// `codex` 0.141.0 closed the early-MVP gaps (#830): restarts resume the
/// session's own thread by id (`codex resume <id>`, picked by
/// `CodexSessionThread`, CROW-1542; it was `resume --last` until that
/// reopened subagent and other-worktree threads), unattended `.job` sessions launch the interactive TUI with
/// approval off and the sandbox bounded (`codex -a never -s workspace-write
/// "$(cat …)"`) — deliberately *not* headless `codex exec`, which is one-shot
/// and would drop a multi-prompt job's typed follow-ups into the shell — and
/// `.review` sessions inline the `/crow-review-pr` skill so they post a real
/// GitHub verdict (the native `codex review` subcommand only prints local
/// findings, so it can't satisfy Crow's review-completion contract).
public struct OpenAICodexAgent: CodingAgent {
    public let kind: AgentKind = .codex
    public let displayName: String = "OpenAI Codex"
    /// Visually distinct from Claude's `"sparkles"`. Easy to swap once
    /// branding firms up.
    public let iconSystemName: String = "terminal.fill"
    /// `true` on the same basis as Cursor/OpenCode/Grok/Antigravity: the badge
    /// means *Crow* can drive the session remotely, not that the harness ships
    /// a native RC protocol. It does **not** put `--rc` on any launch — Codex
    /// has no such flag and `autoLaunchCommand` ignores `remoteControlEnabled`.
    ///
    /// This was `false` on the claim that "Codex's TUI isn't stdin-drivable the
    /// way `crow send` fakes RC for the others" — which is wrong, and was never
    /// what `crow send` does. `TerminalRouter.send` is agent-agnostic: it goes
    /// through tmux `load-buffer` → `paste-buffer` → `send-keys Enter`
    /// (`TmuxBackend.sendText`), a paste into the pane, not a write to the
    /// process's stdin. Verified end-to-end against `codex-cli 0.141.0` in a
    /// live pane (CROW-1001): the pasted payload lands in the composer verbatim
    /// and the trailing Enter submits it. So Codex sessions were already
    /// remotely drivable from Crow's web UI and the badge just said otherwise.
    ///
    /// Native `codex remote-control` is **not** why this is true, and is not
    /// wired — three blockers, any one disqualifying (see the harness matrix):
    /// it demands the managed standalone install at
    /// `~/.codex/packages/standalone/current/codex` and refuses on the npm
    /// build every Crow resolves; its daemon is a machine-global singleton on a
    /// fixed control socket with no per-instance flag, so N per-worktree
    /// sessions can't be addressed individually; and `--remote` points a local
    /// TUI at a remote app server, which is the reverse of Crow's direction —
    /// Crow already *is* the remote surface.
    public let supportsRemoteControl: Bool = true
    public let launchCommandToken: String = "codex"
    public let hookConfigWriter: any HookConfigWriter
    public let stateSignalSource: any StateSignalSource

    /// Every Codex launch Crow emits passes this, so the TUI renders inline in
    /// the pane's main buffer (CROW-1319, ADR-0013 #1319 amendment).
    ///
    /// Codex 0.157.0 made `tui.fullscreen_transcript` the default: the TUI owns
    /// the alternate screen and scrolls its transcript only with the mouse-wheel
    /// events it captures. But Codex turns mouse capture OFF when the enclosing
    /// tmux session reports `#{mouse}` off — which crow-tmux.conf does on
    /// purpose — and falls back to DECSET 1007 alternate scroll, which tmux
    /// drops. Measured on 0.160.1 under the bundled config: `alternate_on=1`,
    /// `mouse_any_flag=0`. That is the one state the web client cannot scroll:
    /// the alt-buffer latch caps xterm's scrollback to 0, and a surface that
    /// isn't mouse-tracking never has its wheel forwarded (#850). The transcript
    /// was unreachable, and a reload re-attached to the same dead state.
    ///
    /// Inline, Codex writes each finished history cell into the terminal's own
    /// scrollback — one clean copy, re-flowed rather than stacked across
    /// resizes — so it joins Cursor in the inline-agent class: unified 50k
    /// history, CROW-606 replay on reload, local wheel scroll, native selection.
    /// The flag predates Crow's Codex floor (present in 0.110), so it needs no
    /// version gate, and it outranks a user's `tui.alternate_screen` setting.
    public static let inlineRenderingFlag = "--no-alt-screen"

    /// The binary plus the root-level `-c` overrides every Crow Codex launch
    /// carries, in order: the startup-notice suppression
    /// (`CodexStartupNotices.configOverrides`, CROW-1410), then the gateway
    /// route (`CodexGatewayArgs.configOverrides`, CROW-1407, empty when
    /// unrouted). `CodexLauncher` and `setup.sh`'s `launch_codex` build the
    /// same prefix.
    public static func launchPrefix(binary: String?, gatewayRoute: CodexGatewayArgs.Route?) -> String {
        (binary ?? "codex") + CodexStartupNotices.configOverrides
            + CodexGatewayArgs.configOverrides(gatewayRoute)
    }

    private let launcher: CodexLauncher

    /// Root-level `-c` overrides that send an unattended `.review`'s approval
    /// requests to Codex's Auto-review reviewer instead of a person (CROW-1406).
    /// These are the same three keys Codex's own `--approve-for-me` flag expands
    /// to (`SharedCliOptions::take_auto_review_config_overrides`, rust-v0.166.0).
    /// Crow spells out the config keys rather than passing the flag, so the
    /// launch reads as exactly what it sets.
    ///
    /// The reviewer is a swap, not a bypass:
    /// - The sandbox stays `workspace-write`. A command the model runs with
    ///   `sandbox_permissions: "require_escalated"` (a `gh pr review` that
    ///   needs network) becomes an approval request. The reviewer agent judges
    ///   it against Codex's risk policy. Only an approved request runs outside
    ///   the sandbox, which is how the verdict reaches GitHub. Never
    ///   `--dangerously-bypass-approvals-and-sandbox` / `-s danger-full-access`.
    /// - A denial goes back to the model as an instruction ("continue only with
    ///   a materially safer alternative"). It is not a card that waits for a
    ///   person, which is why Cursor's `--auto-review` was declined (CROW-1345).
    /// - The circuit breaker aborts the turn with an interrupt. Crow maps
    ///   Codex's `Interrupt` hook to `.waiting` (CROW-1177), so a tripped
    ///   breaker can't look like a finished review.
    ///
    /// Root-level, so they reach `resume <id>` the same way the gateway
    /// overrides do. Per-launch `-c` outranks the user's and the project's
    /// `config.toml`, so the user's global Codex config is never written. Only
    /// managed requirements (an organization policy) outrank it.
    public static let autoReviewConfigOverrides =
        " -c approval_policy=on-request -c approvals_reviewer=auto_review -c sandbox_mode=workspace-write"

    /// Whether the installed `codex` is new enough for
    /// ``autoReviewConfigOverrides`` (`CodexVersionProbe.minimumAutoReviewVersion`).
    /// Defaults to `false`; the daemon re-registers the agent with the probed
    /// answer at boot, the same way it does for async hooks.
    public let autoReviewSupported: Bool

    /// Last-resort search paths for the `codex` binary, used only when the
    /// configured `BinaryOverrides` and a PATH walk both miss. Most users will
    /// resolve through PATH (codex ships via `npm i -g @openai/codex` and
    /// lives wherever the user's Node manager puts globals); this list is just
    /// the historical hardcoded set we used to check first (CROW-484).
    public let fallbackCandidates: [String] = [
        "/opt/homebrew/bin/codex",
        "/usr/local/bin/codex",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path,
    ]

    /// How a launch learns which provider a stored thread was recorded under,
    /// which one it will use (CROW-1409), and where the rollouts a restart
    /// picks its thread from live (CROW-1542). Live reads `$CODEX_HOME`; tests
    /// inject fixed answers and a scratch sessions dir.
    public let threadProviders: CodexThreadProviders

    /// The override that turns on Crow's session skills
    /// (``CodexSessionSkills``, crow#1989), read at each launch, empty when
    /// they aren't installed. The daemon passes the live one; the default is
    /// none, so a test never reads `$CODEX_HOME`. Never on a Manager.
    public let skillsOverride: @Sendable () -> String

    public init(
        hookConfigWriter: any HookConfigWriter = CodexHookConfigWriter(),
        stateSignalSource: any StateSignalSource = CodexSignalSource(),
        threadProviders: CodexThreadProviders = .live,
        autoReviewSupported: Bool = false,
        skillsOverride: @escaping @Sendable () -> String = { "" }
    ) {
        self.hookConfigWriter = hookConfigWriter
        self.stateSignalSource = stateSignalSource
        self.threadProviders = threadProviders
        self.autoReviewSupported = autoReviewSupported
        self.skillsOverride = skillsOverride
        self.launcher = CodexLauncher()
    }

    public func autoLaunchCommand(
        session: Session,
        worktreePath: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?
    ) -> String? {
        autoLaunchCommand(
            session: session, worktreePath: worktreePath,
            remoteControlEnabled: remoteControlEnabled,
            autoPermissionMode: autoPermissionMode, telemetryPort: telemetryPort,
            gatewayRoute: nil)
    }

    /// ``autoLaunchCommand(session:worktreePath:remoteControlEnabled:autoPermissionMode:telemetryPort:)``
    /// routed through a Corveil gateway (CROW-1407). `gatewayRoute` adds the
    /// `CodexGatewayArgs.configOverrides` right after the binary, on every
    /// branch (fresh, resume, job, review). Nil reproduces the protocol method
    /// byte for byte. The key itself is not here: the caller types
    /// `CodexGatewayArgs.keyExportPrefix` ahead of this text.
    public func autoLaunchCommand(
        session: Session,
        worktreePath: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?,
        gatewayRoute: CodexGatewayArgs.Route?
    ) -> String? {
        let codexPath = Self.launchPrefix(binary: launchBinary(), gatewayRoute: gatewayRoute) + skillsOverride()
        // CROW-1319: render inline on every path (see `inlineRenderingFlag`).
        // A fresh launch takes the flag after the binary; a resume takes it
        // after `resume <id>`, whose arguments flatten Codex's TUI options.
        let codex = "\(codexPath) \(Self.inlineRenderingFlag)"
        // CROW-1542: a restart resumes the session's own thread by id, never
        // `resume --last`. `--last` is Codex's pick (the cwd's most recently
        // updated thread) and reopened the Guardian auto-review subagent's
        // thread, or a thread recorded for another worktree. With no eligible
        // thread the restart starts fresh. Computed only on restart branches.
        func relaunch(_ prefix: String) -> String {
            guard let id = sessionThreadID(
                session: session, worktreePath: worktreePath, gatewayRoute: gatewayRoute)
            else { return "\(prefix) \(Self.inlineRenderingFlag)" }
            return "\(prefix) resume \(Self.shellQuoted(id)) \(Self.inlineRenderingFlag)"
        }

        switch session.kind {
        case .work:
            // App-restart / terminal-recovery path (`autoLaunchCommand` only
            // fires for restored terminals — brand-new `.work` sessions are
            // seeded by `launch_codex` in `crow-workspace/setup.sh` via
            // `--command`). Resume this session's thread instead of reopening
            // a blank TUI (#830 — the "no `--continue` in MVP" pin is gone).
            // The thread is the recorded `harnessConversationID`, else the
            // worktree's newest eligible rollout (same cwd, not a subagent,
            // this launch's `model_provider`), else none and a fresh TUI
            // (`CodexSessionThread`, CROW-1542). The provider check is the
            // Manager's gate (CROW-1409): from 0.168.0 / 0.169.0 a
            // cross-provider resume exits 0 to the shell (CROW-1521). This
            // applies to the `.job` / `.review` restarts below as well.
            // No env prefix (Codex has no OTEL equivalent), and no `--rc` —
            // Codex ships no such flag, so `remoteControlEnabled` never changes
            // the launch text even though `supportsRemoteControl` is `true`
            // (the badge tracks the `crow send` paste path, CROW-1001).
            // Mirrors Claude's `--continue`.
            return "\(relaunch(codexPath))\n"
        case .job:
            if !session.reviewPromptDispatched {
                // First launch: feed `.crow-job-prompt.md` as the initial
                // message so Codex starts working unattended. `SessionService`
                // wrote the file and flips `reviewPromptDispatched` after the
                // command goes out.
                //
                // Always the **interactive** TUI, never headless `codex exec`:
                // a job may carry multiple prompts, and `JobScheduler`
                // (`sendSequentially`) types the follow-up prompts into the same
                // tmux pane after the first. `codex exec` is one-shot — it exits
                // after prompt 1, so prompt 2 would be typed at the *shell*,
                // which then executes prose (backticks / `&&` / `$(…)` in the
                // prompt evaluate). The TUI stays alive and consumes typed lines
                // as prompts, matching every other agent's job path (#843 review
                // round 3). Auto-permission just adds the bounded approval +
                // sandbox flags to the same interactive launch.
                let promptPath = (worktreePath as NSString)
                    .appendingPathComponent(".crow-job-prompt.md")
                if autoPermissionMode {
                    // Approval off, workspace-write sandbox still ON — the
                    // bounded analogue of Claude's `--permission-mode auto`
                    // (#830). Deliberately NOT
                    // `--dangerously-bypass-approvals-and-sandbox` /
                    // `-s danger-full-access` (those disable the sandbox; only
                    // for externally-sandboxed runners). Options precede the
                    // positional prompt.
                    return ShellLaunchArgs.evalPromptLaunch(
                        prefix: "\(codex) -a never -s workspace-write",
                        promptPath: promptPath)
                }
                // Auto-permission off: interactive TUI with the initial prompt,
                // default approval policy so the user approves each step.
                return ShellLaunchArgs.evalPromptLaunch(
                    prefix: codex,
                    promptPath: promptPath)
            }
            // Subsequent restarts resume the prior thread by id (interactive;
            // fresh when there is none, CROW-1542). Carry the same bounded
            // auto-permission flags when they're on, so an unattended job
            // resumed after a crowd/app restart doesn't stall at Codex's default
            // approval policy (#843 review round 4 — `codex resume` accepts
            // `-a`/`-s`). `.work` resumes without them (it isn't auto-driven);
            // `.review` carries its own reviewer keys instead (CROW-1406).
            let restart = relaunch(codexPath)
            if autoPermissionMode {
                return "\(restart) -a never -s workspace-write\n"
            }
            return "\(restart)\n"
        case .review:
            // Review sessions inline `.crow-review-prompt.md` (the expanded
            // `/crow-review-pr` skill), exactly like Cursor/OpenCode — the skill
            // body runs `gh pr review …`, which is what satisfies Crow's review
            // completion contract (`IssueTracker.decideReviewCompletions` closes
            // a review only once the viewer has a *posted* GitHub verdict). The
            // native `codex review --base` subcommand only prints local findings
            // and posts nothing, so a review driven by it could never complete
            // and would be re-kicked on every head-SHA advance (#830 review).
            //
            // Kept interactive (not the headless `exec -a never -s
            // workspace-write` path the `.job` branch could use): the inlined
            // skill's `gh pr review` posting step needs network, and the
            // workspace-write sandbox blocks it, so the command has to go
            // through an approval. First launch feeds the prompt; restarts
            // resume the thread.
            //
            // CROW-1406: with `reviewAutoPermissionMode` on and a Codex new
            // enough (`autoReviewSupported`), that approval goes to Codex's
            // Auto-review reviewer (`autoReviewConfigOverrides`) instead of a
            // person, so the run doesn't stall mid-review at a `gh` approval.
            // Off, or on an older Codex, the review stays human-gated there: it
            // stalls at Codex's first approval prompt until someone approves the
            // `gh` call. Either way two startup screens still need a person
            // (documented in the matrix): folder trust, once per clone dir,
            // because Crow never trust-seeds a review clone; and, once the clone
            // is trusted, "Hooks need review" for Crow's own per-session
            // `.codex/hooks.json`, whose hash is not seeded on `.review`.
            let reviewer = autoPermissionMode && autoReviewSupported
                ? Self.autoReviewConfigOverrides : ""
            if !session.reviewPromptDispatched {
                let promptPath = (worktreePath as NSString)
                    .appendingPathComponent(".crow-review-prompt.md")
                return ShellLaunchArgs.evalPromptLaunch(
                    prefix: "\(codexPath)\(reviewer) \(Self.inlineRenderingFlag)",
                    promptPath: promptPath)
            }
            return "\(relaunch("\(codexPath)\(reviewer)"))\n"
        case .manager:
            // Manager sessions never auto-launch an agent — Crow drives them
            // externally. Matches `CursorAgent`'s `.manager` contract.
            return nil
        }
    }

    public func generatePrompt(
        session: Session,
        worktrees: [SessionWorktree],
        ticketURL: String?,
        provider: Provider?,
        codeProvider: Provider?
    ) async -> String {
        await launcher.generatePrompt(
            session: session,
            worktrees: worktrees,
            ticketURL: ticketURL,
            provider: provider,
            codeProvider: codeProvider
        )
    }

    public func launchCommand(
        sessionID: UUID,
        worktreePath: String,
        prompt: String
    ) async throws -> String {
        try await launchCommand(
            sessionID: sessionID, worktreePath: worktreePath, prompt: prompt,
            gatewayRoute: nil)
    }

    /// The handoff launch, routed through a Corveil gateway (CROW-1407). Nil
    /// `gatewayRoute` is exactly the protocol method.
    public func launchCommand(
        sessionID: UUID,
        worktreePath: String,
        prompt: String,
        gatewayRoute: CodexGatewayArgs.Route?
    ) async throws -> String {
        try await launcher.launchCommand(
            sessionID: sessionID,
            worktreePath: worktreePath,
            prompt: prompt,
            gatewayRoute: gatewayRoute,
            skillsOverride: skillsOverride()
        )
    }

    public func managerLaunchCommand(
        sessionName: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?,
        conversationID: String? = nil
    ) -> String {
        managerLaunchCommand(
            sessionName: sessionName, remoteControlEnabled: remoteControlEnabled,
            autoPermissionMode: autoPermissionMode, telemetryPort: telemetryPort,
            conversationID: conversationID, gatewayRoute: nil)
    }

    /// The Manager launch, routed through its gateway (CROW-1407): a tagged
    /// Manager's workspace's (none when it has none, CROW-1478), an untagged
    /// one's `managerGateway` — the same rule Claude follows. The
    /// result is persisted as the Manager terminal's `command`, which is safe
    /// because the overrides name the key's env var and never hold the key.
    public func managerLaunchCommand(
        sessionName: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?,
        conversationID: String?,
        gatewayRoute: CodexGatewayArgs.Route?
    ) -> String {
        // Codex's Manager is a plain TUI — no auto-prompt, no `--rc` flag, no
        // auto-permission knob (CROW-433). Terminal backend appends the
        // submitting Enter, so we return the command without a trailing
        // newline.
        //
        // Resume-by-id when Crow has captured this Manager's thread
        // (CROW-1281). Never `resume --last`: that is cwd-scoped and extra
        // Managers sharing `{devRoot}` would shuffle. A missing id is a first
        // launch — a fresh TUI. Both render inline (CROW-1319), the same as a
        // work session: the Manager is an agent surface on the same web client.
        //
        // Emitting no `--rc` also keeps the Manager off the RC badge: the
        // Manager's bookkeeping gates on `" --rc"` appearing in the built
        // command rather than on `supportsRemoteControl`
        // (`SessionService.ensureManagerSession`), so the CROW-1001 flip
        // leaves this path exactly as it was — same as Cursor's Manager.
        //
        // CROW-1409: Codex 0.166 refuses a by-id resume recorded under another
        // `model_provider` and drops the pane to a shell, so the id is dropped
        // (fresh TUI) unless the thread's recorded provider is known to equal
        // this launch's. Unknown counts as a mismatch. 0.167 shows a read-only
        // notice instead of erroring; the gate still avoids it, and the
        // startup-prompt watch answers it if the gate guesses wrong (CROW-1425).
        let codexPath = Self.launchPrefix(binary: launchBinary(), gatewayRoute: gatewayRoute)
        if let id = resumableThreadID(conversationID, gatewayRoute: gatewayRoute) {
            return "\(codexPath) resume \(Self.shellQuoted(id)) \(Self.inlineRenderingFlag)"
        }
        return "\(codexPath) \(Self.inlineRenderingFlag)"
    }

    /// `conversationID` when a by-id resume will open it, else nil (CROW-1409).
    /// Logs one line when a stored id is dropped, naming both providers.
    func resumableThreadID(
        _ conversationID: String?, gatewayRoute: CodexGatewayArgs.Route?
    ) -> String? {
        guard let id = HarnessConversationID.sanitize(conversationID) else { return nil }
        let current = CodexThreadProvider.launchProvider(
            route: gatewayRoute, configured: threadProviders.configured)
        guard let recorded = threadProviders.recorded(id) else {
            CrowLog.info("[OpenAICodexAgent] Manager thread \(id) has no readable rollout provider (this launch uses '\(current)'); starting a fresh Codex TUI instead of resuming by id (CROW-1409)")
            return nil
        }
        guard recorded == current else {
            CrowLog.info("[OpenAICodexAgent] Manager thread \(id) was recorded under model_provider '\(recorded)' but this launch uses '\(current)'; starting a fresh Codex TUI, since Codex refuses a cross-provider resume (CROW-1409)")
            return nil
        }
        return id
    }

    /// The thread a `.work` / `.job` / `.review` restart resumes, or nil for a
    /// fresh thread (CROW-1542, `CodexSessionThread`). Nil too when no rollout
    /// tree is configured (`threadProviders.sessionsDir`).
    func sessionThreadID(
        session: Session, worktreePath: String, gatewayRoute: CodexGatewayArgs.Route?
    ) -> String? {
        guard let sessionsDir = threadProviders.sessionsDir() else { return nil }
        let provider = CodexThreadProvider.launchProvider(
            route: gatewayRoute, configured: threadProviders.configured)
        return CodexSessionThread.resumeID(
            recorded: session.harnessConversationID, cwd: worktreePath,
            notBefore: session.createdAt, provider: provider, sessionsDir: sessionsDir)
    }

    /// `'…'` for the shell, with embedded single quotes escaped.
    static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Codex TUI exposes `/rename` for the current thread (CROW-629).
    public func sessionRenameSlashCommand(newName: String) -> String? {
        "/rename \(newName)\n"
    }

    /// Codex writes one NDJSON rollout per session under a global, date-partitioned
    /// tree — `<codexHome>/sessions/<YYYY>/<MM>/<DD>/rollout-<ISO-ts>-<uuid>.jsonl` —
    /// and records the working directory it ran in on the first line
    /// (`session_meta.payload.cwd`, verified against `codex-cli` 0.100–0.141 rollouts).
    /// `codexHome` honors `$CODEX_HOME` (`CodexHome`), the same tree the launch,
    /// trust-seed, and hook paths use, so a user who relocates it is still covered.
    ///
    /// Unlike Claude, the rollouts are NOT partitioned by working directory, so a
    /// worktree path can't be turned into a directory path. Attribution is instead
    /// by **content**: the source scans the whole `sessions` tree recursively but
    /// carries a `cwdFilter`, and the collector keeps only the rollouts whose
    /// recorded `cwd` equals this worktree (`AgentLogCwdReader`). A rollout with no
    /// readable cwd is dropped rather than guessed — an unattributable transcript
    /// is worse than a missing one (CROW-1089).
    ///
    /// `harnessSessionID` is unused: the exact rollout filename also encodes a
    /// timestamp, so a bare session id can't name the file, and cwd-matching is
    /// the reliable selector regardless. The format is `.logDir` (the reserved
    /// "concatenate per-session files into one NDJSON artifact" case) because a
    /// Crow session may span several `codex`/`codex resume` invocations in the same
    /// worktree, each its own rollout; the collector concatenates all cwd-matches
    /// chronologically.
    public func logSources(worktreePath: String, harnessSessionID: String?) -> [AgentLogSource] {
        return [.directory(
            CodexHome.sessionsDir(), format: .logDir, fileExtension: "jsonl",
            fileNamePrefix: "rollout-", recursive: true, cwdFilter: worktreePath)]
    }
}
