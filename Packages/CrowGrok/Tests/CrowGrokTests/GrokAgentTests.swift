import Foundation
import Testing
@testable import CrowGrok
@testable import CrowCore

@Suite("GrokAgent")
struct GrokAgentTests {
    private let agent = GrokAgent()

    @Test func protocolMembers() {
        #expect(agent.kind == .grok)
        #expect(agent.displayName == "Grok Build")
        #expect(agent.iconSystemName == "bolt.fill")
        #expect(agent.supportsRemoteControl == true)
        #expect(agent.usesAlternateScreen == false)
        #expect(agent.launchCommandToken == "grok")
        #expect(agent.sessionRenameSlashCommand(newName: "my-session") == "/rename my-session\n")
    }

    @Test func autoLaunchCommandWorkSession() {
        let session = Session(name: "test", agentKind: .grok)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        // Work sessions launch a bare `grok` TUI — no `-p`, no prompt file,
        // no always-approve when Crow Auto is off.
        #expect(cmd?.hasSuffix("grok'\n") == true)
        #expect(cmd?.contains(" -p ") == false)
        #expect(cmd?.contains(".crow-job-prompt.md") == false)
        #expect(cmd?.contains("--always-approve") == false)
        #expect(cmd?.contains("--deny") == false)
    }

    @Test func autoLaunchCommandWorkSessionAutoPermissionMode() {
        // `.work` + autoPermissionMode is `--always-approve` + hard `--deny`
        // so a ticket that asks to open a PR can `gh pr create` without the
        // operator running `/always-approve` in the TUI (CROW-1037).
        let session = Session(name: "test", agentKind: .grok)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: true,
            telemetryPort: nil
        )
        #expect(cmd?.contains("--always-approve") == true)
        #expect(cmd?.contains("--deny") == true)
        #expect(cmd?.contains("--permission-mode auto") == false)
        #expect(cmd?.contains("--yolo") == false)
        #expect(cmd?.contains(" || { [ $? -eq 2 ] && ") == true)
        #expect(cmd?.contains(" -p ") == false)
        #expect(cmd?.contains(".crow-job-prompt.md") == false)
    }

    @Test func autoLaunchCommandIgnoresTelemetryAndRemoteControl() {
        // Grok has no OTEL exporter and no `--rc` flag. Remote control is
        // `crow send` pasting into the TUI (`TerminalRouter.send`, a tmux
        // `paste-buffer`, not stdin), and Grok 2.0's machine-global `/remote`
        // is declined (CROW-1573). Toggling these must not change the work
        // launch text.
        let session = Session(name: "test", agentKind: .grok)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: true,
            autoPermissionMode: false,
            telemetryPort: 4318
        )
        #expect(cmd?.hasSuffix("grok'\n") == true)
        #expect(cmd?.contains("OTEL_") == false)
        #expect(cmd?.contains("--rc") == false)
    }

    /// Grok Build 2.0's native Remote Control (`/remote`) is declined
    /// (CROW-1573). It has no launch flag, makes the whole machine the target,
    /// and persists enrollment in `GROK_HOME`, so the Remote Control toggle
    /// must never change a Grok launch line. RC on must equal RC off exactly,
    /// for every kind, either Auto setting, and the Manager.
    @Test func remoteControlToggleNeverChangesLaunchLine() {
        for kind in [SessionKind.work, .job, .review] {
            for auto in [false, true] {
                let session = Session(name: "rc", kind: kind, agentKind: .grok)
                let off = agent.autoLaunchCommand(
                    session: session, worktreePath: "/tmp/wt",
                    remoteControlEnabled: false, autoPermissionMode: auto, telemetryPort: nil
                )
                let on = agent.autoLaunchCommand(
                    session: session, worktreePath: "/tmp/wt",
                    remoteControlEnabled: true, autoPermissionMode: auto, telemetryPort: nil
                )
                #expect(off != nil)
                #expect(on == off, "kind \(kind) auto \(auto)")
                #expect(on?.contains("remote") == false, "kind \(kind) auto \(auto)")
            }
        }
        for conversationID in [nil, "grok-ses"] as [String?] {
            let off = agent.managerLaunchCommand(
                sessionName: "Manager 2", remoteControlEnabled: false,
                autoPermissionMode: false, telemetryPort: nil, conversationID: conversationID
            )
            let on = agent.managerLaunchCommand(
                sessionName: "Manager 2", remoteControlEnabled: true,
                autoPermissionMode: false, telemetryPort: nil, conversationID: conversationID
            )
            #expect(on == off)
            #expect(!on.contains("remote"))
        }
    }

    @Test func autoLaunchCommandJobSessionFirstLaunch() {
        // First job launch runs headlessly (`--prompt-file`), then chains into `-c` (#859 / CROW-1144).
        let session = Session(name: "job", kind: .job, agentKind: .grok)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd != nil)
        #expect(cmd?.contains(" --prompt-file ") == true)
        #expect(cmd?.contains("; ") == true)
        #expect(cmd?.contains(" && ") == false)
        #expect(cmd?.contains(" -c") == true)
        #expect(cmd?.contains(".crow-job-prompt.md") == true)
        #expect(cmd?.contains(".crow-review-prompt.md") == false)
        // Auto-permission off → no always-approve / deny flags.
        #expect(cmd?.contains("--permission-mode") == false)
        #expect(cmd?.contains("--always-approve") == false)
        #expect(cmd?.contains("--deny") == false)
        #expect(cmd?.hasSuffix("\n") == true)
    }

    @Test func autoLaunchCommandJobSessionAutoPermissionMode() {
        // `.job` + autoPermissionMode adds `--always-approve` + hard `--deny`
        // to both legs (CROW-1037). Not `--permission-mode auto` (classifier)
        // and not the `--yolo` alias.
        let session = Session(name: "job", kind: .job, agentKind: .grok)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: true,
            telemetryPort: nil
        )
        #expect(cmd?.contains("--always-approve") == true)
        #expect(cmd?.contains("--deny") == true)
        #expect(cmd?.contains("--permission-mode auto") == false)
        #expect(cmd?.contains("--yolo") == false)
    }

    @Test func autoLaunchCommandReviewSessionFirstLaunch() {
        let session = Session(name: "review", kind: .review, agentKind: .grok)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd != nil)
        #expect(cmd?.contains(" --prompt-file ") == true)
        #expect(cmd?.contains(" -c") == true)
        #expect(cmd?.contains(".crow-review-prompt.md") == true)
        #expect(cmd?.contains(".crow-job-prompt.md") == false)
    }

    @Test func autoLaunchCommandReviewNeverAutoApproves() {
        // Reviews stay human-gated even when reviewAutoPermissionMode is on
        // (autoPermissionMode == true here). `.work`/`.job` Auto is
        // `--always-approve`; reviews are not.
        let session = Session(name: "review", kind: .review, agentKind: .grok)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: true,
            telemetryPort: nil
        )
        #expect(cmd?.contains("--permission-mode") == false)
        #expect(cmd?.contains("--always-approve") == false)
        #expect(cmd?.contains("--deny") == false)
    }

    @Test func autoLaunchCommandReviewSessionSubsequentLaunch() {
        // After the initial prompt has been dispatched, a restart resumes the
        // TUI with `-c` (no headless re-run).
        var session = Session(name: "review", kind: .review, agentKind: .grok)
        session.reviewPromptDispatched = true
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd != nil)
        #expect(cmd?.contains(".crow-review-prompt.md") == false)
        #expect(cmd?.contains(" -p ") == false)
        #expect(cmd?.contains(" -c") == true)
        #expect(cmd?.hasSuffix("\n") == true)
    }

    @Test func autoLaunchCommandJobSubsequentLaunchCarriesAutoFlags() {
        var session = Session(name: "job", kind: .job, agentKind: .grok)
        session.reviewPromptDispatched = true
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: true,
            telemetryPort: nil
        )
        #expect(cmd?.contains(" -c") == true)
        #expect(cmd?.contains(" -p ") == false)
        #expect(cmd?.contains("--always-approve") == true)
    }

    @Test func autoLaunchCommandManagerSessionUnsupported() {
        let session = Session(name: "manager", kind: .manager, agentKind: .grok)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd == nil)
    }

    @Test func managerLaunchCommandHasNoFlags() {
        let cmd = agent.managerLaunchCommand(
            sessionName: "my-session",
            remoteControlEnabled: true,
            autoPermissionMode: true,
            telemetryPort: 4318
        )
        // Shell-quoted resolved binary (`findBinary() ?? "grok"`), no flags, no
        // trailing newline. Quoted like Cursor's manager path so a spaced
        // `defaults.binaries.grok` override can't word-split (#861 review r8).
        #expect(cmd.hasPrefix("'"))
        #expect(cmd.hasSuffix("'"))
        #expect(cmd.contains("grok"))
        #expect(!cmd.contains("--rc"))
        #expect(!cmd.contains("--name"))
        #expect(!cmd.contains("\n"))
    }

    @Test func managerLaunchCommandContinuesWhenConversationCaptured() {
        // Grok has no resume-by-id; isolated cwd makes `-c` last-in-folder safe.
        let cmd = agent.managerLaunchCommand(
            sessionName: "Manager 2",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil,
            conversationID: "grok-ses"
        )
        #expect(cmd.contains(" -c"))
        #expect(!cmd.contains("--continue"))
    }

    /// The handoff path (`GrokAgent.launchCommand` → `GrokLauncher.launchCommand`)
    /// must launch the *passed* binary — the caller threads the override-aware
    /// `findBinary()` result — not a bare PATH walk. Otherwise a
    /// `defaults.binaries.grok` pin is ignored on `crow handoff-agent --agent
    /// grok` and the colliding `superagent-ai/grok-cli` can win (#861 review r8).
    /// Prove the launcher honors its `binary:` argument, shell-quoted so a spaced
    /// override path stays intact. A small `.work` seed is positional (CROW-1144),
    /// not `--prompt-file`.
    @Test func launcherHandoffCommandUsesPassedBinaryQuoted() async throws {
        let launcher = GrokLauncher()
        let cmd = try await launcher.launchCommand(
            sessionID: UUID(),
            worktreePath: "/tmp/wt",
            prompt: "do the thing",
            binary: "/opt/my tools/grok"
        )
        #expect(cmd.contains("'/opt/my tools/grok'"))
        #expect(cmd.contains("eval \"'/opt/my tools/grok' -- "))
        #expect(!cmd.contains("--prompt-file"))
        #expect(!cmd.contains(" -c"))
    }

    @Test func workHandoffSeedsInteractiveTUI() async throws {
        let cmd = try await agent.launchCommand(
            sessionID: UUID(), worktreePath: "/tmp/wt", prompt: "do the thing",
            sessionKind: .work)
        #expect(cmd.contains("_CROW_P=$(< "))
        #expect(cmd.contains(" -- $(printf '%q'"))
        #expect(!cmd.contains("--prompt-file"))
        #expect(!cmd.contains(" -c"))
    }

    @Test func reviewHandoffStaysHeadlessThenContinue() async throws {
        // Unattended review: keep `--prompt-file` then `-c` so the inlined
        // skill body never becomes argv (CROW-1144).
        let cmd = try await agent.launchCommand(
            sessionID: UUID(), worktreePath: "/tmp/wt", prompt: "review this",
            sessionKind: .review)
        #expect(cmd.contains("--prompt-file"))
        #expect(cmd.contains(" -c"))
        #expect(!cmd.contains("_CROW_P="))
    }

    @Test func jobHandoffStaysHeadlessThenContinue() async throws {
        let cmd = try await agent.launchCommand(
            sessionID: UUID(), worktreePath: "/tmp/wt", prompt: "run the job",
            sessionKind: .job)
        #expect(cmd.contains("--prompt-file"))
        #expect(cmd.contains(" -c"))
        #expect(!cmd.contains("_CROW_P="))
    }

    @Test func existentialDispatchSplitsWorkFromReview() async throws {
        // `handoffAgent` holds the agent as `any CodingAgent`. Pin that the
        // kind-aware override dispatches through the existential, not the
        // protocol default that would always seed interactively.
        let erased: any CodingAgent = GrokAgent()
        let review = try await erased.launchCommand(
            sessionID: UUID(), worktreePath: "/tmp/wt", prompt: "p",
            sessionKind: .review)
        #expect(review.contains("--prompt-file"))
        let work = try await erased.launchCommand(
            sessionID: UUID(), worktreePath: "/tmp/wt", prompt: "p",
            sessionKind: .work)
        #expect(work.contains("_CROW_P=$(< "))
        #expect(!work.contains("--prompt-file"))
    }

    @Test func kindlessLaunchCommandSeedsInteractively() async throws {
        let cmd = try await agent.launchCommand(
            sessionID: UUID(), worktreePath: "/tmp/wt", prompt: "p")
        #expect(cmd.contains("_CROW_P=$(< "))
        #expect(!cmd.contains("--prompt-file"))
    }

    // MARK: - Grok Build 2.x ask-mode pin (CROW-1572)

    /// The default agent is the 1.x / unreadable-probe agent: unpinned.
    @Test func defaultAgentIsUnpinned() {
        #expect(GrokAgent().pinAskPermissionMode == false)
    }

    private var pinned: GrokAgent { GrokAgent(pinAskPermissionMode: true) }

    @Test func twoXWorkAutoOffLaunchesInAskMode() {
        let cmd = pinned.autoLaunchCommand(
            session: Session(name: "w", agentKind: .grok), worktreePath: "/tmp/wt",
            remoteControlEnabled: false, autoPermissionMode: false, telemetryPort: nil)
        #expect(cmd?.hasSuffix("' --permission-mode default\n") == true)
        #expect(cmd?.contains("--always-approve") == false)
        #expect(cmd?.contains("||") == false)
    }

    @Test func twoXWorkAutoOnKeepsAlwaysApproveAndDeny() {
        let cmd = pinned.autoLaunchCommand(
            session: Session(name: "w", agentKind: .grok), worktreePath: "/tmp/wt",
            remoteControlEnabled: false, autoPermissionMode: true, telemetryPort: nil)
        #expect(cmd?.contains("--always-approve --deny 'Bash(rm -rf /)'") == true)
        #expect(cmd?.contains("--permission-mode auto") == false)
        #expect(cmd?.hasSuffix(" --permission-mode default; }\n") == true)
    }

    /// Reviews stay human-gated on 2.x: both legs in ask even with review
    /// Auto on, so the resumed TUI doesn't open in Auto-review.
    @Test func twoXReviewPinsAskOnBothLegs() {
        for auto in [false, true] {
            let cmd = pinned.autoLaunchCommand(
                session: Session(name: "r", kind: .review, agentKind: .grok), worktreePath: "/tmp/wt",
                remoteControlEnabled: false, autoPermissionMode: auto, telemetryPort: nil)
            #expect(cmd?.contains("--always-approve") == false)
            #expect(cmd?.components(separatedBy: "--permission-mode default").count == 3)
            #expect(cmd?.hasSuffix("' --permission-mode default -c\n") == true)
        }
        var resumed = Session(name: "r", kind: .review, agentKind: .grok)
        resumed.reviewPromptDispatched = true
        let cmd = pinned.autoLaunchCommand(
            session: resumed, worktreePath: "/tmp/wt",
            remoteControlEnabled: false, autoPermissionMode: false, telemetryPort: nil)
        #expect(cmd?.hasSuffix("' --permission-mode default -c\n") == true)
    }

    @Test func twoXJobAutoOffPinsAskAutoOnDoesNot() {
        let off = pinned.autoLaunchCommand(
            session: Session(name: "j", kind: .job, agentKind: .grok), worktreePath: "/tmp/wt",
            remoteControlEnabled: false, autoPermissionMode: false, telemetryPort: nil)
        #expect(off?.contains("' --permission-mode default --prompt-file ") == true)
        let on = pinned.autoLaunchCommand(
            session: Session(name: "j", kind: .job, agentKind: .grok), worktreePath: "/tmp/wt",
            remoteControlEnabled: false, autoPermissionMode: true, telemetryPort: nil)
        #expect(on?.contains("' --always-approve --deny ") == true)
        // Ask appears only in the exit-2 fallbacks, never beside the Auto flags.
        #expect(on?.contains("' --permission-mode default --prompt-file ") == true)
        #expect(on?.hasSuffix("' --permission-mode default -c; }\n") == true)
        #expect(on?.contains("--permission-mode default --always-approve") == false)
        #expect(on?.contains("--always-approve --permission-mode") == false)
    }

    @Test func twoXManagerPinsAsk() {
        let first = pinned.managerLaunchCommand(
            sessionName: "Manager 2", remoteControlEnabled: false,
            autoPermissionMode: true, telemetryPort: nil)
        #expect(first.hasSuffix("' --permission-mode default"))
        let resumed = pinned.managerLaunchCommand(
            sessionName: "Manager 2", remoteControlEnabled: false,
            autoPermissionMode: false, telemetryPort: nil, conversationID: "grok-ses")
        #expect(resumed.hasSuffix("' --permission-mode default -c"))
    }

    @Test func twoXSeededWorkLaunchPinsAsk() async throws {
        let cmd = try await pinned.launchCommand(
            sessionID: UUID(), worktreePath: "/tmp/wt", prompt: "do it", sessionKind: .work)
        #expect(cmd.contains("--permission-mode default -- $(printf '%q'"))
        let unpinned = try await GrokAgent().launchCommand(
            sessionID: UUID(), worktreePath: "/tmp/wt", prompt: "do it", sessionKind: .work)
        #expect(!unpinned.contains("--permission-mode"))
    }

    // MARK: - Identity probe (CROW-911)

    /// A resolved binary whose `--help` lists grok-build's own flags is xAI's
    /// grok-build — even with no vendor branding — so the probe accepts it.
    @Test func identityProbeAcceptsGrokBuildFlags() async {
        let runner = FakeProbeRunner(outputs: [
            "--version": "grok 0.4.1",
            "--help": """
                Usage: grok [OPTIONS]
                Options:
                  --prompt-file <PATH>     Read the prompt from a file (headless)
                  --prompt-json <JSON>     Structured prompt input
                  --permission-mode <MODE> ask | auto | bypassPermissions
                  --always-approve         Approve every tool call (alias --yolo)
                  -c, --continue           Resume the last session
                """,
        ])
        let agent = GrokAgent(probeRunner: runner)
        #expect(await agent.verifyBinaryIdentity(atPath: "/opt/homebrew/bin/grok") == true)
    }

    /// The colliding community `superagent-ai/grok-cli` (a Node conversational
    /// client for xAI's API) carries none of grok-build's flags — even though it
    /// legitimately mentions xAI — so the probe rejects it. This is the exact
    /// false-positive CROW-911 fixes.
    @Test func identityProbeRejectsCommunityGrokCli() async {
        let runner = FakeProbeRunner(outputs: [
            "--version": "1.2.3",
            "--help": """
                Grok CLI — a conversational AI assistant powered by xAI's Grok.
                Usage: grok [prompt]
                Options:
                  --model <NAME>   Model to use
                  --api-key <KEY>  xAI API key
                  --help           Show help
                """,
        ])
        let agent = GrokAgent(probeRunner: runner)
        #expect(await agent.verifyBinaryIdentity(atPath: "/opt/homebrew/bin/grok") == false)
    }

    /// A binary that prints nothing (or a spawn failure that yields `""`) can't
    /// be identified, so it's treated as the foreign tool and rejected.
    @Test func identityProbeRejectsEmptyOutput() async {
        let agent = GrokAgent(probeRunner: FakeProbeRunner(outputs: [:]))
        #expect(await agent.verifyBinaryIdentity(atPath: "/opt/homebrew/bin/grok") == false)
    }

    /// A foreign `grok --version` may exit non-zero yet still print a marker; the
    /// probe merges stdout+stderr and matches it regardless of exit status.
    @Test func identityProbeToleratesNonZeroExit() async {
        let runner = FakeProbeRunner(
            outputs: ["--version": "grok --prompt-file supported", "--help": ""],
            failing: ["--version"]
        )
        let agent = GrokAgent(probeRunner: runner)
        #expect(await agent.verifyBinaryIdentity(atPath: "/opt/homebrew/bin/grok") == true)
    }

    /// The Red from #912 review: a `grok` that never exits and ignores
    /// cancellation must not stall boot. The shared probe's timeout is a *hard*
    /// bound on the awaiting task — it returns `""` at the cap even against a
    /// runner that never completes. Uses a tiny injected timeout so the test is
    /// instant. (Lives here as well as in `CrowCore` because Grok's
    /// `verifyBinaryIdentity` is the original caller this bound was written for.)
    @Test func probeHardBoundsAgainstNeverCompletingRunner() async {
        let out = await BinaryIdentityProbe.run(
            "/opt/homebrew/bin/grok",
            "--help",
            runner: NeverRunner(),
            timeoutNanos: 50_000_000  // 50ms
        )
        #expect(out == "")
    }
}

/// Canned `--version` / `--help` responder for the identity probe, keyed by the
/// probe arg — lets a test hand `verifyBinaryIdentity` grok-build vs the
/// colliding community `grok` output without spawning a subprocess. Args listed
/// in `failing` throw `.nonZeroExit` carrying their output (a foreign binary
/// that exits non-zero but still prints).
private struct FakeProbeRunner: ShellRunner {
    let outputs: [String: String]
    var failing: Set<String> = []

    func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
        let arg = args.dropFirst().first ?? ""
        let out = outputs[arg] ?? ""
        if failing.contains(arg) {
            throw ShellRunnerError.nonZeroExit(exitCode: 2, output: out)
        }
        return out
    }
}

/// A `ShellRunner` that never completes and ignores cancellation — the exact
/// shape from the #912 review repro. Proves the shared probe's timeout bounds the
/// awaiting task rather than relying on the runner cooperating. Uses an *unsafe*
/// continuation deliberately: the leak (never resumed) is the intended scenario,
/// so a checked continuation would only emit a spurious misuse diagnostic.
private struct NeverRunner: ShellRunner {
    func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        return ""  // unreachable
    }
}
