import Foundation
import CrowCore

/// `CodingAgent` conformer for Grok Build (`xai-org/grok-build`, binary
/// `grok`) — xAI's official Rust coding-agent harness. Structurally mirrors
/// `OpenCodeAgent`: Grok runs an interactive TUI, so remote control is
/// `crow send` pasting into the TUI (`TerminalRouter.send`, a tmux
/// `paste-buffer` and not stdin; works for every agent) rather than a
/// launch flag. Grok Build 2.0's native `/remote` is declined (CROW-1573):
/// it has no launch flag, makes the whole machine the target, and persists
/// its state in `GROK_HOME`. Seeded `.work` uses grok
/// 1.0.5's positional `[PROMPT]` (interactive TUI from turn one);
/// `.job`/`.review` keep run-then-continue because `--prompt-file` is
/// single-turn *headless* and a "turn" is a full agentic loop (CROW-1144).
///
/// Grok's hook schema is Claude/Cursor-compatible, so its state bridge is the
/// good tier: per-worktree `.grok/hooks/crow.json` with the session UUID baked
/// in (`GrokHookConfigWriter`, exact per-session resolution — no `cwd` match).
/// Project hooks require folder trust, seeded for Crow-created worktrees by
/// `GrokTrustSeeder` (never `.review` clones).
///
/// Flags re-probed against grok **1.0.5** (2026-08-27) for the launch-shape
/// split (CROW-1144); originally pinned to `xai-org/grok-build@main`
/// (2026-07-25). That repo is a periodic mirror of xAI's monorepo, closed to
/// external PRs, so every flag is a version-pinned re-check target — see
/// `GrokLaunchArgs`, `GrokSignalSource`, and `docs/agent-harness-matrix.md`.
public struct GrokAgent: CodingAgent {
    public let kind: AgentKind = .grok
    public let displayName: String = "Grok Build"
    /// Distinct from Claude's `"sparkles"`, Codex's `"terminal.fill"`,
    /// Cursor's `"cursorarrow.rays"`, and OpenCode's code-brackets glyph.
    public let iconSystemName: String = "bolt.fill"
    /// `true` because `crow send` drives the TUI: `TerminalRouter.send` is a tmux
    /// `paste-buffer` + Enter into the pane, not stdin, and that still submits
    /// on Grok Build 2.0.7. There is no native RC flag behind it. Grok 2.0's
    /// `/remote` is declined because it targets the whole machine and persists
    /// its enrollment in `GROK_HOME` (CROW-1573, the matrix's Remote control
    /// section). Wiring the ACP agent server (`grok agent serve` /
    /// `grok agent stdio`) as a structured channel is a separate, deferred item.
    public let supportsRemoteControl: Bool = true
    public let launchCommandToken: String = "grok"
    public let hookConfigWriter: any HookConfigWriter
    public let stateSignalSource: any StateSignalSource

    private let launcher: GrokLauncher

    /// Runs the `--version` / `--help` identity probe. Injectable so tests can
    /// stub the binary's output without spawning a real subprocess; production
    /// uses `ProcessShellRunner` (the same runner provider backends use).
    private let probeRunner: any ShellRunner

    /// Whether launches with Crow Auto off carry `--permission-mode default`
    /// (CROW-1572). `true` only when `GrokVersionProbe` read a 2.x unified
    /// banner at boot, where a bare TUI opens in Auto-review rather than ask.
    /// Defaults to `false`, which is today's exact launch line for grok 1.x and
    /// for an unreadable or timed-out version probe. `crowd` re-registers the
    /// agent with the probe's verdict (`CrowDaemon`, next to the Codex probe).
    public let pinAskPermissionMode: Bool

    /// Last-resort search paths for the `grok` binary, used only when the
    /// configured `BinaryOverrides` and a PATH walk both miss (CROW-484).
    ///
    /// ⚠️ **`grok` collides** with the community `superagent-ai/grok-cli`, which
    /// also installs a binary named `grok`. So a bare PATH/fallback match is
    /// **identity-probed** before registration marks Grok Build available
    /// (`verifyBinaryIdentity` — a foreign `grok` is shown disabled, CROW-911).
    /// Users can also pin xAI's Grok Build via `defaults.binaries.grok` in
    /// `{devRoot}/.claude/config.json`; that explicit override is consulted
    /// before the PATH walk (`BinaryOverrides`, keyed on `AgentKind.rawValue` =
    /// `"grok"`) **and bypasses the probe** as authoritative.
    public let fallbackCandidates: [String] = [
        "/opt/homebrew/bin/grok",
        "/usr/local/bin/grok",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/grok").path,
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok/bin/grok").path,
    ]

    public init(
        hookConfigWriter: any HookConfigWriter = GrokHookConfigWriter(),
        stateSignalSource: any StateSignalSource = GrokSignalSource(),
        probeRunner: any ShellRunner = ProcessShellRunner(),
        pinAskPermissionMode: Bool = false
    ) {
        self.hookConfigWriter = hookConfigWriter
        self.stateSignalSource = stateSignalSource
        self.probeRunner = probeRunner
        self.pinAskPermissionMode = pinAskPermissionMode
        self.launcher = GrokLauncher()
    }

    public func autoLaunchCommand(
        session: Session,
        worktreePath: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?
    ) -> String? {
        // `launchBinary()`, not `findBinary()`: Grok identity-probes (its `grok`
        // collides with `superagent-ai/grok-cli`, CROW-911), and since CROW-1058
        // discovery may probe *past* a failing candidate to a genuine one
        // further down PATH. A fresh walk here would still return the impostor
        // at the head of the list, so launch reads the path discovery actually
        // verified. Behavior for a single-`grok` box is unchanged.
        let grokPath = launchBinary() ?? "grok"

        switch session.kind {
        case .work:
            // Unseeded interactive TUI — the user types their prompt. Seeded
            // `.work` (workspace skill / handoff) goes through `launchCommand`,
            // which uses positional `[PROMPT]` so the TUI is steerable from
            // turn one (CROW-1144). No env prefix (Grok reads its creds from
            // its own config), no `-c` (MVP `.work` doesn't auto-resume), no
            // remote-control flag (remote control is `crow send` pasting into
            // the TUI, which works for every agent; Grok 2.0's machine-global
            // `/remote` is declined, CROW-1573). Crow Auto maps to `--always-approve`
            // + hard `--deny` so a ticket that asks to open a PR can
            // `gh pr create` without a second in-TUI `/always-approve`
            // (CROW-1037). Auto off stays a bare `grok` on 1.x; on 2.x it is
            // `grok --permission-mode default`, because a bare 2.x TUI opens
            // in Auto-review (CROW-1572).
            return GrokLaunchArgs.bareCommand(
                binary: grokPath,
                autoPermissionMode: autoPermissionMode,
                pinAskMode: pinAskPermissionMode
            )
        case .job, .review:
            // Unattended: first launch runs the prompt file headlessly, then
            // chains into `-c` to resume in the interactive TUI. `--prompt-file`
            // is single-turn headless (a "turn" is the whole agentic loop),
            // which is correct here — no mid-run steering — and wrong for
            // `.work` (CROW-1144). Subsequent restarts skip the headless
            // re-run and resume the TUI only. `reviewPromptDispatched` gates both.
            //
            // Auto-permission is `.work`/`.job` only: reviews stay human-gated
            // (the headless leg does the read-only analysis — read-only tools
            // don't prompt in Grok's default mode — and the human approves the
            // final `gh pr review` post in the resumed TUI). `.job` Auto is
            // `--always-approve` + `--deny`, same as `.work` (CROW-1037).
            // On 2.x the human gate needs `--permission-mode default` on the
            // resumed TUI, which otherwise opens in Auto-review (CROW-1572).
            // Review prompts are agent-aware: SessionService.buildReviewPrompt
            // inlines the crow-review-pr SKILL body (Grok has no Crow
            // slash-command engine).
            let autoForJob = (session.kind == .job) && autoPermissionMode
            if !session.reviewPromptDispatched {
                let promptFile = session.kind == .review
                    ? ".crow-review-prompt.md"
                    : ".crow-job-prompt.md"
                let promptPath = (worktreePath as NSString)
                    .appendingPathComponent(promptFile)
                return GrokLaunchArgs.firstLaunchChainedCommand(
                    binary: grokPath,
                    promptPath: promptPath,
                    autoPermissionMode: autoForJob,
                    pinAskMode: pinAskPermissionMode
                )
            }
            return GrokLaunchArgs.resumeTUICommand(
                binary: grokPath,
                autoPermissionMode: autoForJob,
                pinAskMode: pinAskPermissionMode
            )
        case .manager:
            // Manager sessions never auto-launch an agent — Crow drives them
            // externally. Matches Codex/OpenCode/Cursor's `.manager` contract.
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
            codeProvider: codeProvider,
            jiraMCPAvailable: GrokMCPConfigWriter.claudeHasJiraServer()
        )
    }

    public func launchCommand(
        sessionID: UUID,
        worktreePath: String,
        prompt: String
    ) async throws -> String {
        // Kindless signature cannot prove this isn't `.review` / `.job`.
        // `handoffAgent` calls the kind-aware overload below with the live
        // `session.kind`. Fail closed to the *interactive* seed: the bug this
        // closed (CROW-1144) was a `.work` session stuck behind headless
        // `--prompt-file`, and a prompt past `argvPromptByteLimit` still
        // falls back to the chained form.
        try await launcher.launchCommand(
            sessionID: sessionID,
            worktreePath: worktreePath,
            prompt: prompt,
            binary: launchBinary() ?? "grok",
            seedInteractively: true,
            pinAskMode: pinAskPermissionMode
        )
    }

    public func launchCommand(
        sessionID: UUID,
        worktreePath: String,
        prompt: String,
        sessionKind: SessionKind
    ) async throws -> String {
        // `.work` (and `.manager`) seed the interactive TUI via positional
        // prompt. `.job` / `.review` stay headless `--prompt-file` then `-c`
        // — unattended, and review inlines a skill body that would blow
        // ARG_MAX as argv (CROW-1144).
        try await launcher.launchCommand(
            sessionID: sessionID,
            worktreePath: worktreePath,
            prompt: prompt,
            binary: launchBinary() ?? "grok",
            seedInteractively: sessionKind == .work || sessionKind == .manager,
            pinAskMode: pinAskPermissionMode
        )
    }

    public func managerLaunchCommand(
        sessionName: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?,
        conversationID: String? = nil
    ) -> String {
        // Grok's Manager is a plain TUI — no auto-prompt, no remote-control /
        // auto-permission knob (parity with Codex/OpenCode). Shell-quoted (like
        // `CursorAgent.managerLaunchCommand`, the other colliding-token adapter):
        // `grok` collides with `superagent-ai/grok-cli`, so `defaults.binaries.grok`
        // is the *expected* config here, and an override path with a space would
        // otherwise word-split when the terminal backend runs it (#861 review r8).
        //
        // Grok has no resume-by-id flag (`-c` is last-in-cwd). Extra Managers
        // isolate their cwd (CROW-1281), so `-c` after a captured conversation
        // is cwd-safe; a missing id is a first launch — bare TUI.
        //
        // On 2.x the Manager is pinned to ask mode like every other non-Auto
        // launch (CROW-1572): a bare 2.x TUI would otherwise open in
        // Auto-review. 1.x keeps the bare line.
        let bin = GrokLaunchArgs.shellQuote(launchBinary() ?? "grok")
            + (pinAskPermissionMode ? GrokLaunchArgs.askModeFlag : "")
        if HarnessConversationID.sanitize(conversationID) != nil {
            return "\(bin) -c"
        }
        return bin
    }

    /// Grok's TUI exposes `/rename` (alias `/title`) for the current session
    /// (verified in `docs/user-guide/04-slash-commands.md`), so a Crow rename
    /// stays in sync (CROW-629).
    public func sessionRenameSlashCommand(newName: String) -> String? {
        "/rename \(newName)\n"
    }

    /// Substrings that identify a resolved `grok` binary as xAI's grok-build
    /// rather than the colliding community `superagent-ai/grok-cli`. Matched
    /// case-insensitively against the combined `grok --version` + `grok --help`
    /// output; **any** one match confirms identity (OR, not AND) so a single
    /// upstream flag rename can't grey out a genuine install, while the Node-
    /// based community CLI — which carries none of these — is rejected.
    ///
    /// These are all grok-build-specific **flag names** already verified against
    /// `xai-org/grok-build@main` in `GrokLaunchArgs` (headless + permission
    /// surface); clap lists every flag in `--help`, so a real grok-build always
    /// prints them. Deliberately **not** vendor branding (`xai` / `x.ai`): the
    /// community `grok-cli` is *itself* an xAI Grok API client and may reference
    /// xAI in its own help text, which would false-positive a branding match.
    /// The conversational Node CLI has a wholly different flag set (`--model`,
    /// `--api-key`, …) and none of these.
    ///
    /// ⚠️ **Version-pinned re-check target** — grok-build's `--help`/`--version`
    /// text is upstream (a PR-closed mirror of xAI's monorepo, same as the
    /// launch flags), so re-verify these markers on each sync. If a rewrite ever
    /// drops all of them, the user's escape hatch is an explicit
    /// `defaults.binaries.grok` pin, which bypasses this probe entirely.
    ///
    /// Re-verified on `grok 2.0.7 [unified]` and `grok 1.0.98` (CROW-1572):
    /// all four markers are in both `--help` outputs, and none of Cursor's
    /// markers (`--approve-mcps`, `--trust`, `cursor_api_key`,
    /// `cursor_api_endpoint`) is, so the two probes stay disjoint even though
    /// 2.x accepts Cursor's flag aliases. Unchanged here.
    static let identityMarkers = [
        "--prompt-file", "--prompt-json", "--permission-mode", "--always-approve",
    ]

    /// Identity-probe the resolved `grok` binary before registration marks it
    /// available (CROW-911). Probes `grok --help` (and, only if that yields no
    /// marker, `grok --version`) and looks for any `identityMarkers` substring —
    /// a match means xAI's grok-build, no match means the colliding community
    /// `grok` and the agent is shown disabled.
    ///
    /// Only reached for a PATH/fallback match: an explicit `defaults.binaries.grok`
    /// pin is trusted without probing (`AgentDiscovery.evaluate`).
    public func verifyBinaryIdentity(atPath path: String) async -> Bool {
        // `--help` first: every marker is a `--help` flag, so a genuine
        // grok-build matches on the first spawn and `--version` never runs (one
        // fewer subprocess per boot). `--version` is only a fallback for a
        // foreign binary that prints its banner there instead. An empty result
        // (a binary that prints nothing, or a probe timeout) simply matches no
        // marker and returns false — no separate empty-string branch needed.
        await BinaryIdentityProbe.matches(
            path: path,
            args: ["--help", "--version"],
            markers: Self.identityMarkers,
            runner: probeRunner)
    }

    /// Grok Build writes one NDJSON transcript per session under a per-worktree
    /// directory named by URL-encoding the working directory:
    /// `<grokHome>/sessions/<url-encoded-cwd>/<session-uuid>/chat_history.jsonl`,
    /// where `grokHome` honors `$GROK_HOME` (`GrokHome`, the same tree the
    /// trust-seed path reads) and the directory name percent-encodes the absolute
    /// worktree path — `/` → `%2F`, dashes preserved (`GrokSessionDir`, verified
    /// against a live tree in #1090).
    ///
    /// That encoded directory makes Grok — like Claude — a harness whose durable
    /// logs are **partitioned by working directory**, so a worktree path maps
    /// directly to its transcripts with no per-file `cwd` head-read: attribution is
    /// exact by construction, and a directory that doesn't decode to this worktree
    /// simply isn't looked at. The source is therefore a plain `.jsonl` directory
    /// (no `cwdFilter`), recursive to reach the `<session-uuid>/` subdirectories,
    /// and filtered to `chat_history.jsonl` so the sibling `events.jsonl` /
    /// `hunk_records.jsonl` / cwd-level `prompt_history.jsonl` are left out. Grok
    /// already writes NDJSON, so no transform is needed.
    ///
    /// `harnessSessionID` is unused: the Grok session UUID names a *subdirectory*,
    /// not the file (the filename is always `chat_history.jsonl`), and the
    /// `chat_history` prefix already selects exactly this worktree's transcripts —
    /// so the source is the same whether or not an id is known, mirroring Codex.
    /// (Consequence: when a worktree holds a single Grok session, the live
    /// collector's `agent_session_id` sidecar hint is the filename stem
    /// `chat_history`; the backfill path, which needs the real UUID for
    /// idempotency, recovers it from the parent directory instead.)
    public func logSources(worktreePath: String, harnessSessionID: String?) -> [AgentLogSource] {
        let sessionDir = (GrokHome.sessionsDir() as NSString)
            .appendingPathComponent(GrokSessionDir.encode(worktreePath))
        return [.directory(
            sessionDir, format: .jsonl,
            fileExtension: "jsonl", fileNamePrefix: "chat_history", recursive: true)]
    }
}
