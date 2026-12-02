import Foundation
import CrowCore

/// `CodingAgent` conformer for the Cursor CLI (`agent` binary). Mirrors the
/// shape of `ClaudeCodeAgent` — resume on restart (`--continue`),
/// auto-permission flags for unattended `.job`/`.review`, and per-worktree
/// hook config with the Crow session UUID baked in (see
/// `CursorHookConfigWriter`, #829). Remote control is enabled: Cursor runs an
/// interactive TUI, so `crow send` (the agent-agnostic tmux paste-buffer path
/// in `SessionService`, not stdin — CROW-1001) drives it; no per-launch RC flag
/// needed. Cursor CLI 2026.08.26's `agent persist` is **not** that flag and is
/// not wired (CROW-1175): it is Cursor's own tmux wrapper, no-ops when `$TMUX`
/// is set (every Crow pane), and still needs an attached TUI for paste. Cursor's
/// hook engine is a superset of Claude Code's — same exit-code 0/2 protocol,
/// accepts `CLAUDE_PROJECT_DIR` as an alias — which is why the
/// `HookConfigWriter` / `StateSignalSource` pair works rather than being a
/// no-op like Codex's per-session writer.
public struct CursorAgent: CodingAgent {
    public let kind: AgentKind = .cursor
    public let displayName: String = "Cursor"
    /// Visually distinct from Claude's `"sparkles"` and Codex's
    /// `"terminal.fill"`. Easy to swap once branding firms up.
    public let iconSystemName: String = "cursorarrow.rays"
    /// `true` because Crow can drive the interactive TUI via `crow send` (tmux
    /// paste-buffer, not stdin — CROW-1001). There is **no** per-launch RC flag.
    ///
    /// Native `agent persist` (Cursor CLI ≥ 2026.08.26) is **not** why this is
    /// true, and is not wired (CROW-1175). Persist is Cursor's own tmux wrapper
    /// (`tmux -L cursor-agent`); it no-ops when `$TMUX` is already set, which
    /// every Crow pane has, so launching it from Crow would never persist.
    /// After `/detach` there is no composer for `crow send` to paste into.
    /// `crow recreate-terminal` keeps `--continue`. See the harness matrix.
    public let supportsRemoteControl: Bool = true
    /// Cursor's interactive TUI paints inline in the main buffer and never
    /// issues `smcup`. `alternate-screen on` is therefore inert. Live capture
    /// against a Cursor pane (CROW-1010) showed a single clean transcript —
    /// not stacked TUI frames — so this surface keeps the unified 50k
    /// scrollback and the #850 local-viewport wheel. Crow still classifies
    /// the window as an agent surface (mouse-mode swallow, wheel routing).
    public let usesAlternateScreen: Bool = false
    /// Cursor's CLI installs under **two** names for the same executable —
    /// `cursor-agent` and the generic `agent` — both symlinked into PATH from
    /// `~/.local/share/cursor-agent/versions/<v>/cursor-agent`. Crow prefers
    /// `cursor-agent`, which no *other* tool installs. Cursor itself can still
    /// repoint it: its Grok channel switch (CROW-1571) links `cursor-agent` and
    /// `agent` to Grok Build's `agent-host`, which `identityVerdict` catches.
    ///
    /// `agent` demonstrably does collide: **xAI's grok-build installs its own
    /// `~/.grok/bin/agent`**, and on a box with both, that one won the PATH walk.
    /// Crow then built a Cursor command and ran Grok's binary, which died on the
    /// first flag it doesn't have (`error: unexpected argument '--force' found`)
    /// — CROW-989, the collision CROW-484 accepted as a theoretical risk actually
    /// firing. CI runners (Azure DevOps, TeamCity) ship an `agent` too.
    ///
    /// Preferring the unambiguous name makes resolution independent of PATH
    /// order (`resolveBinary` is token-major: every PATH entry is searched for
    /// `cursor-agent` before any is searched for `agent`). The legacy name stays
    /// as an alias so an older install still resolves — and, if *that* is what
    /// resolves, `verifyBinaryIdentity` confirms it's really Cursor before
    /// registration marks the agent available. An explicit
    /// `defaults.binaries.cursor` pin still overrides everything and skips the
    /// probe.
    public let launchCommandToken: String = "cursor-agent"
    public let alternateLaunchCommandTokens: [String] = ["agent"]
    public let hookConfigWriter: any HookConfigWriter
    public let stateSignalSource: any StateSignalSource

    private let launcher: CursorLauncher

    /// Runs the `--help` / `--version` identity probe. Injectable so tests can stub the
    /// binary's output without spawning a real subprocess; production uses
    /// `ProcessShellRunner` (the same runner provider backends use).
    private let probeRunner: any ShellRunner

    /// Last-resort search paths for Cursor's CLI, used only when the configured
    /// `BinaryOverrides` and a PATH walk both miss. `cursor-agent` entries come
    /// first for the same reason the token does — a hardcoded `…/bin/agent` is
    /// just as capable of being grok-build's as a PATH one, and the identity
    /// probe covers a `.fallback` match exactly like a `.path` one.
    public let fallbackCandidates: [String] = [
        "/opt/homebrew/bin/cursor-agent",
        "/usr/local/bin/cursor-agent",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/cursor-agent").path,
        "/opt/homebrew/bin/agent",
        "/usr/local/bin/agent",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agent").path,
    ]

    public init(
        hookConfigWriter: any HookConfigWriter = CursorHookConfigWriter(),
        stateSignalSource: any StateSignalSource = CursorSignalSource(),
        probeRunner: any ShellRunner = ProcessShellRunner()
    ) {
        self.hookConfigWriter = hookConfigWriter
        self.stateSignalSource = stateSignalSource
        self.probeRunner = probeRunner
        self.launcher = CursorLauncher()
    }

    /// The binary text every Cursor launch path interpolates — the one place
    /// this adapter decides what to exec (CROW-1058).
    ///
    /// `launchBinary()`, never `findBinary()`. `findBinary()` re-walks PATH at
    /// exec time and may land on a *different* `agent` than the one
    /// registration identity-probed: grok-build mirrors its own into
    /// `~/.grok/bin` and `~/.local/bin`, and that second walk is how a session
    /// configured as Cursor came up running grok even though `cursor-agent` was
    /// installed and the boot probe had passed. `launchBinary()` returns the
    /// path discovery verified, and — because Cursor declares an alias — `nil`
    /// rather than an unverified `…/bin/agent`.
    ///
    /// The `nil` fallback is `launchCommandToken`: `cursor-agent`, the
    /// *unambiguous* name. Never the `agent` alias, so no Cursor launch text can
    /// name grok-build's binary under any resolution outcome — the required
    /// outcome, since running the colliding tool is not a success. A bare token
    /// is still worth emitting rather than refusing outright: the pane runs a
    /// login shell whose PATH is richer than `crowd`'s, so a `cursor-agent` the
    /// daemon couldn't see may well resolve there — and if it doesn't, the
    /// failure is an honest `command not found: cursor-agent`.
    ///
    /// Reaching the fallback at all is off the normal path: Cursor only enters
    /// the launchable `agents` map once discovery verified a binary (CROW-989),
    /// and that verified path is exactly what gets pinned.
    private var resolvedLaunchBinary: String {
        launchBinary() ?? launchCommandToken
    }

    public func autoLaunchCommand(
        session: Session,
        worktreePath: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?
    ) -> String? {
        let agentPath = CursorLaunchArgs.shellQuote(resolvedLaunchBinary)
        // The `--trust` workspace-trust seed (skips the folder-trust dialog on a
        // fresh worktree — the per-launch analogue of `ClaudeTrustSeeder`,
        // CROW-890) rides EVERY launch path, `.review` included as of CROW-954.
        // The original review carve-out left unattended reviews stuck on
        // "Workspace Trust Required" while already carrying `--force`, so the
        // dialog gated nothing a reviewer could act on — and the clone's real
        // defense is `stripCursorConfigFromReviewClone`, which now re-runs on
        // every launch via `prepareWorktreeForAgentLaunch`. See
        // `CursorLaunchArgs.trustSuffix` for the full rationale. The
        // auto-permission flags (`--force --approve-mcps`) still apply per the
        // caller's opt-in (unchanged). See `CursorLaunchArgs` for why `--sandbox`
        // is left unset (#829). The seed also rides `--continue` resume —
        // harmless: the first launch already recorded the saved trust decision.
        let launchArgs = CursorLaunchArgs.launchSuffix(
            seedTrust: true,
            autoPermissionMode: autoPermissionMode)

        switch session.kind {
        case .work:
            // Interactive TUI — the user types their prompt. No env prefix
            // (Cursor reads `CURSOR_API_KEY` from the shell; GUI-stored creds
            // are inherited otherwise), no `--continue` (resume is scoped to
            // `.job`/`.review` restart, #829; a fresh work TUI without resume is
            // a deliberate product choice), no remote-control flag (remote
            // control is `crow send` typing into the TUI — agent-agnostic,
            // handled by the `send` RPC → `TerminalRouter.send`). Deliberately
            // **not** `agent persist` (CROW-1175): persist is Cursor's own tmux
            // wrapper and no-ops when `$TMUX` is set, which this pane has.
            // The `--trust` seed always applies, and the auto-permission flags
            // when the opt-in coder-view toggle is on (#586) — both come from
            // `launchArgs`.
            return "\(agentPath)\(launchArgs)\n"
        case .job, .review:
            // Jobs and reviews share the same dispatch shape: a pre-written
            // initial prompt file (`.crow-job-prompt.md` / `.crow-review-prompt.md`)
            // is fed as the positional prompt on first launch so Cursor starts
            // working unattended. Cursor's interactive TUI accepts a positional
            // prompt directly, so this one session gives unattended dispatch,
            // full hook coverage (`CursorSignalSource`), and `crow send` remote
            // control at once — no headless `-p` chain needed (unlike
            // OpenCode's batch `run`, which *must* chain `--continue` for a
            // TUI). The auto-permission flags above make it truly hands-off.
            //
            // On subsequent app restarts we resume the conversation with
            // `--continue` (landed CLI 2026-01-16) instead of re-running the
            // whole prompt or dropping into a cold TUI (#829). This is also
            // the recreate-terminal / tmux-rebuild path. `agent persist` does
            // **not** replace it (CROW-1175): persist no-ops inside `$TMUX`
            // and would leave `crow send` with no TUI after `/detach`.
            //
            // Review prompts are agent-aware: SessionService.buildReviewPrompt
            // inlines the crow-review-pr SKILL body for Cursor so the `agent`
            // CLI gets a self-contained brief — no slash-command engine
            // needed (#431). `reviewPromptDispatched` gates both kinds.
            //
            // `endOfOptions: true` puts a literal `--` before the prompt (CROW-968).
            // `agent` is commander-based (`Usage: agent [options] [command]
            // [prompt...]`) and claims any argv element starting with `-` as an
            // option, so a prompt whose first character is a hyphen kills the
            // launch — which is exactly what the review SKILL's `---` frontmatter
            // did. Stripping that frontmatter is the fix; this is the belt to its
            // braces, and covers a user's job prompt that happens to start with
            // `-`. Verified against the installed binary: `agent --list-models
            // --bogus` errors, `agent --list-models -- --bogus` parses clean.
            if !session.reviewPromptDispatched {
                let promptFile = session.kind == .review
                    ? ".crow-review-prompt.md"
                    : ".crow-job-prompt.md"
                let promptPath = (worktreePath as NSString)
                    .appendingPathComponent(promptFile)
                return ShellLaunchArgs.evalPromptLaunch(
                    prefix: "\(agentPath)\(launchArgs)",
                    promptPath: promptPath,
                    endOfOptions: true)
            }
            return "\(agentPath)\(launchArgs) --continue\n"
        case .manager:
            // Manager sessions never auto-launch an agent — Crow drives them
            // externally. Returning nil here is the contract, not a gap.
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
        // Seeds trust for every kind (CROW-954). The CROW-890 "fail closed"
        // default — never seed, because a kindless signature can't prove the
        // worktree isn't `.review` — is moot now that `.review` seeds too, so
        // Cursor no longer needs the kind-aware overload at all and the
        // `CodingAgent` protocol default (which drops `sessionKind` and lands
        // here) is correct for every caller.
        try await launcher.launchCommand(
            sessionID: sessionID,
            worktreePath: worktreePath,
            prompt: prompt,
            binary: resolvedLaunchBinary,
            seedTrust: true
        )
    }

    public func managerLaunchCommand(
        sessionName: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?,
        conversationID: String? = nil
    ) -> String {
        // Cursor's Manager is an orchestration TUI — no auto-prompt. Resume
        // by captured `chatId` when Crow has one (CROW-1281); never `--continue`
        // (cwd-scoped last-chat, which shuffles extra Managers). Cursor has no
        // `--rc`/`--name` equivalent, so remote control doesn't apply (CROW-433).
        // Not `agent persist` either (CROW-1175 — same `$TMUX` no-op as the
        // worker launch). It carries the
        // `--trust` workspace-trust seed (the cwd may be fresh to Cursor's
        // trust ledger — parity with Claude seeding the Manager cwd, CROW-890),
        // plus the auto-permission flags so `crow`/`gh`/`git` orchestration runs
        // without per-call approval when the Manager toggle is on (parity with
        // Claude's `--permission-mode auto`; `--sandbox` deliberately unset so
        // the Manager's out-of-workspace `crow`/`gh`/`git worktree` calls aren't
        // network/filesystem-blocked — see `CursorLaunchArgs`). Terminal backend
        // appends the submitting Enter, so we return the command without a
        // trailing newline to match the cross-agent convention.
        let agentPath = CursorLaunchArgs.shellQuote(resolvedLaunchBinary)
        return agentPath
            + CursorLaunchArgs.resumeSuffix(conversationID)
            + CursorLaunchArgs.launchSuffix(
                seedTrust: true, autoPermissionMode: autoPermissionMode)
    }

    /// Cursor CLI exposes `/rename` for naming sessions (CROW-629).
    public func sessionRenameSlashCommand(newName: String) -> String? {
        "/rename \(newName)\n"
    }

    /// Substrings that identify a resolved binary as Cursor's CLI rather than
    /// another tool installed under the same name. Matched case-insensitively
    /// against `--help` output; **any** one match confirms identity (OR, not
    /// AND), so a single upstream flag rename can't grey out a genuine install.
    ///
    /// These are the flags this adapter actually hands the binary
    /// (`CursorLaunchArgs`: `--trust`, `--force --approve-mcps`) plus Cursor's
    /// two env-var names. That choice is deliberate: the probe then answers the
    /// question the launch actually depends on — *does this binary understand the
    /// flags we're about to pass it?* — which is precisely what CROW-989 got
    /// wrong. `--force` alone is excluded as too generic to discriminate.
    ///
    /// Deliberately **not** the `Usage:` line: `cursor-agent --help` prints
    /// `Usage: agent [options] …` (the binary reports its generic argv[0] name),
    /// so matching on "cursor-agent" there would reject every genuine install.
    ///
    /// Verified against the installed `cursor-agent 2026.08.04-aaa8809` (and
    /// again on `2026.10.22-27dcf5f`, CROW-1571), and checked negative against
    /// `grok 1.0.0` (grok-build's `agent`), whose help carries none of them. It
    /// offers `--always-approve` / `--allow` / `--deny` instead.
    ///
    /// These alone already reject the Grok Build 2.0 host that Cursor's
    /// `update --channel grok` installs. Live `agent-host 2.0.7 --help` lists none
    /// of them (CROW-1571 review), but the rejection gives no reason.
    /// `identityVerdict` adds Grok checks that run first and say *why*
    /// (`agent-host` symlink, `grokBuildHelpMarkers`), and keeps a `grok…`
    /// `--version` backstop. The binary does contain `--trust` and
    /// `CURSOR_API_KEY` as strings (in its docs and subcommands), so a future help
    /// text could share these markers. ⚠️ Re-verify on each Cursor CLI baseline bump, alongside the
    /// launch flags in `CursorLaunchArgs` (they're the same upstream surface).
    /// If a rewrite ever drops all of them, the user's escape hatch is an
    /// explicit `defaults.binaries.cursor` pin, which bypasses this probe.
    static let identityMarkers = [
        "--approve-mcps", "--trust", "cursor_api_key", "cursor_api_endpoint",
    ]

    /// Flags that only Grok Build's CLI carries: the same set `GrokAgent`
    /// identity-probes for. Any one in `--help` means the binary is Grok Build,
    /// whatever Cursor markers it also prints (CROW-1571).
    ///
    /// Live `agent-host 2.0.7 --help` (the "unified" host Cursor's
    /// `update --channel grok` switches to) lists all four, and none of
    /// Cursor's markers. So the plain marker probe already rejects it, but with no
    /// reason. This check rejects it *as Grok Build*, so the boot log can name
    /// the switch-back command. Because it runs before the Cursor markers, it
    /// also wins if Grok's help ever shares one of them. Checked negative against
    /// legacy `cursor-agent 2026.10.22-27dcf5f` and `2026.12.01-2cce722`
    /// `--help`; present in `grok 1.0.67 --help`.
    static let grokBuildHelpMarkers = [
        "--prompt-file", "--prompt-json", "--permission-mode", "--always-approve",
    ]

    /// Identity-probe the resolved binary before registration marks Cursor
    /// available (CROW-989). Only reached for a PATH/`fallbackCandidates` match:
    /// an explicit `defaults.binaries.cursor` pin is trusted without probing
    /// (`AgentDiscovery.evaluate`).
    public func verifyBinaryIdentity(atPath path: String) async -> Bool {
        await identityVerdict(atPath: path) == .confirmed
    }

    /// The probe, with a reason when the binary turns out to be Grok Build.
    ///
    /// Cursor's CLI can now switch itself to Grok Build: `cursor-agent update
    /// --channel grok`, or a background switch Cursor runs on its own behind a
    /// server-side gate. The switch repoints `~/.local/bin/agent` (and usually
    /// `cursor-agent`) at `$GROK_HOME/bin/agent-host`. The same token Crow
    /// verified yesterday may now exec Grok, which takes none of
    /// `CursorLaunchArgs`. Crow detects that and shows Cursor disabled with the
    /// switch-back command. It does not map Cursor's flags onto Grok's: a
    /// switched install reaches Crow through Grok Build's own adapter, which
    /// picks Grok's flags.
    ///
    /// Checks, cheapest first; any Grok signal wins over the Cursor markers:
    ///
    /// 1. **Symlink target** (no spawn). The path resolves to a file named
    ///    `agent-host…`, the layout Cursor's switch writes
    ///    (`$GROK_HOME/bin/agent-host` → `../downloads/agent-host-<v>-<platform>`).
    /// 2. **`--help`**. Empty output, a probe timeout or no Cursor marker is
    ///    rejected with no reason, exactly as before. A Grok-only flag
    ///    (`grokBuildHelpMarkers`) is rejected as Grok Build.
    /// 3. **`--version`**, only when `--help` looks like Cursor. A line that
    ///    starts with `grok` (case-insensitive) is Grok Build. Legacy Cursor
    ///    prints a bare build stamp (`2026.10.22-27dcf5f`). Cursor's own switch
    ///    code accepts an agent-host only when its `--version` reads
    ///    `grok <v> (<hash>) [unified]` (live 2.0.7:
    ///    `grok 2.0.7 (11c359439e88, public 1.0.98) [unified]`). This is a
    ///    backstop for a Grok help text that shares Cursor's markers and carries
    ///    no Grok-only flag. 2.0.7's top-level help is not such a text. A
    ///    `--version` that fails or times out isn't evidence of Grok, so the
    ///    `--help` verdict stands.
    ///
    /// A genuine legacy install costs two spawns (`--help` + `--version`) where
    /// it used to cost one. Every other outcome keeps the one-spawn cost and the
    /// verdict it had before.
    public func identityVerdict(atPath path: String) async -> BinaryIdentityVerdict {
        if Self.linksToGrokAgentHost(path) {
            return .rejected(reason: Self.grokBuildReason("it links to Grok's agent-host"))
        }
        let help = await BinaryIdentityProbe.run(path, "--help", runner: probeRunner).lowercased()
        if Self.grokBuildHelpMarkers.contains(where: { help.contains($0) }) {
            return .rejected(reason: Self.grokBuildReason("its --help lists Grok Build flags"))
        }
        guard Self.identityMarkers.contains(where: { help.contains($0) }) else {
            return .rejected(reason: nil)
        }
        let version = await BinaryIdentityProbe.run(path, "--version", runner: probeRunner)
        if Self.reportsGrokVersion(version) {
            return .rejected(reason: Self.grokBuildReason("its --version reports Grok Build"))
        }
        return .confirmed
    }

    /// `true` when some line of `--version` output starts with `grok`, compared
    /// case-insensitively after trimming. Any line, not just the first: the
    /// probe merges stderr, so a warning can print ahead of the version.
    /// Tolerant on purpose: `grok 2.0.7 (…) [unified]` (what Cursor's switch
    /// code expects) and a hypothetical `Grok Build 2.0.5` both match.
    static func reportsGrokVersion(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            line.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("grok")
        }
    }

    /// `true` when `path`'s symlink (one hop, or fully resolved) lands on a file
    /// named `agent-host…`: Grok Build's binary as Cursor's channel switch links
    /// it. A genuine Cursor install resolves to
    /// `~/.local/share/cursor-agent/versions/<v>/cursor-agent`, never this.
    static func linksToGrokAgentHost(_ path: String) -> Bool {
        var names: [String] = []
        if let hop = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
            names.append((hop as NSString).lastPathComponent)
        }
        names.append(URL(fileURLWithPath: path).resolvingSymlinksInPath().lastPathComponent)
        return names.contains { $0.lowercased().hasPrefix("agent-host") }
    }

    /// The boot-log reason for a binary that turned out to be Grok Build.
    /// Names the switch-back command from Cursor's own CLI (its switch notice
    /// reads "`agent` runs the Grok CLI; `cursor-agent update --channel cursor`
    /// switches back"). Doesn't suggest pinning *this* binary: a
    /// `defaults.binaries.cursor` pin skips the probe and would launch Grok with
    /// Cursor's flags.
    static func grokBuildReason(_ evidence: String) -> String {
        "it is Grok Build (\(evidence)), which doesn't take Cursor's launch flags. "
            + "If Cursor's Grok channel switch did this, `cursor-agent update --channel cursor` "
            + "switches back; otherwise use the Grok Build agent, or pin a legacy Cursor build "
            + "via defaults.binaries.cursor"
    }

    /// The `cursor-agent` CLI writes each chat to a content-addressed SQLite store
    /// under a global tree — `<cursorHome>/chats/<chatId>/<subId>/store.db` — with
    /// the working directory it ran in recorded in the **sibling `meta.json`**
    /// (verified against `cursor-agent 2026.08.04`). `cursorHome` honors
    /// `$CURSOR_CONFIG_DIR` (`CursorHome`), the same tree the MCP-bridge path uses.
    ///
    /// Like Codex — and unlike Claude — the stores are NOT partitioned by working
    /// directory, so a worktree path can't be turned into a directory path.
    /// Attribution is by **content**: the source scans the whole `chats` tree
    /// recursively for `store.db` files but carries a `cwdFilter`, and the
    /// collector keeps only the chats whose recorded `cwd` equals this worktree.
    /// Because Cursor records the cwd in the sibling `meta.json` (not the
    /// transcript), the collector reads it via `CursorStore.recordedCwd` rather
    /// than `AgentLogCwdReader`; a chat with no readable cwd is dropped rather than
    /// guessed — an unattributable transcript is worse than a missing one
    /// (CROW-1095).
    ///
    /// `harnessSessionID` is unused: the store is named by a content hash tree, not
    /// a session id, and cwd-matching is the reliable selector regardless. The
    /// format is `.sqlite` (`CursorStore` extracts the ordered messages at upload
    /// time); a Crow session may span several `<subId>` chats in the same worktree,
    /// each its own `store.db`, so the collector concatenates all cwd-matches
    /// chronologically. `fileNamePrefix: "store"` + `fileExtension: "db"` selects
    /// exactly `store.db` — in lockstep with the backfill scanner's exact
    /// `store.db` name match (`BackfillScanner.cursorStoreFiles`), so a stray
    /// `*.db` a tool might drop under `<CursorHome>/chats` can't slip into the live
    /// path even with a matching cwd (the same lockstep CROW-1089 added
    /// `fileNamePrefix` for Codex's `rollout-`). The `-wal`/`-shm` siblings are
    /// already excluded by the `db` extension (`db-wal`/`db-shm`).
    public func logSources(worktreePath: String, harnessSessionID: String?) -> [AgentLogSource] {
        return [.directory(
            CursorHome.chatsDir(), format: .sqlite, fileExtension: "db",
            fileNamePrefix: "store", recursive: true, cwdFilter: worktreePath)]
    }
}
