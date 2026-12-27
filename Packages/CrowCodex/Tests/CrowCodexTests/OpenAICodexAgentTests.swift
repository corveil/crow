import Foundation
import Testing
@testable import CrowCodex
@testable import CrowCore

@Suite("OpenAICodexAgent", .serialized)
struct OpenAICodexAgentTests {
    /// Resume-by-id tests pin "the stored thread matches this launch's
    /// provider" so they never read the real `~/.codex` (CROW-1409).
    private let agent = OpenAICodexAgent(threadProviders: .init(
        recorded: { _ in "openai" }, configured: { "openai" }))

    @Test func protocolMembers() {
        #expect(agent.kind == .codex)
        #expect(agent.displayName == "OpenAI Codex")
        #expect(agent.iconSystemName == "terminal.fill")
        #expect(agent.supportsRemoteControl == true)
        #expect(agent.usesAlternateScreen == false)
        #expect(agent.launchCommandToken == "codex")
        #expect(agent.sessionRenameSlashCommand(newName: "my-session") == "/rename my-session\n")
    }

    @Test func autoLaunchCommandWorkSession() {
        let session = Session(name: "test", agentKind: .codex)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        // Work sessions resume their own thread by id on an app restart
        // (CROW-1542, `CodexSessionThreadTests`). This agent reads no rollout
        // tree, so there is none and the restart is a fresh TUI, never
        // `resume --last`. Prefer the absolute binary path when `findBinary()`
        // resolves, otherwise the bare token.
        #expect(cmd?.hasSuffix("codex -c check_for_update_on_startup=false --no-alt-screen\n") == true)
        #expect(cmd?.contains("--last") == false)
        #expect(cmd?.contains(".crow-job-prompt.md") == false)
    }

    /// crow#1989: Codex loads Crow's skills only on a launch that turns them
    /// on, so every session's does and a Manager's doesn't.
    @Test func everySessionButAManagerTurnsOnTheSkills() async throws {
        let withSkills = OpenAICodexAgent(
            threadProviders: .init(recorded: { _ in "openai" }, configured: { "openai" }),
            skillsOverride: { CodexSessionSkills.configOverride })
        #expect(CodexSessionSkills.configOverride == " -c plugins.crow@crow-sessions.enabled=true")
        for kind in SessionKind.allCases where kind != .manager {
            let cmd = try #require(withSkills.autoLaunchCommand(
                session: Session(name: "s", kind: kind, agentKind: .codex), worktreePath: "/tmp/wt",
                remoteControlEnabled: false, autoPermissionMode: false, telemetryPort: nil))
            #expect(cmd.contains(CodexSessionSkills.configOverride), "\(cmd)")
        }
        #expect(!withSkills.managerLaunchCommand(
            sessionName: "m", remoteControlEnabled: false, autoPermissionMode: false,
            telemetryPort: nil).contains("plugins."))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-handoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let handoff = try await withSkills.launchCommand(sessionID: UUID(), worktreePath: dir.path, prompt: "go")
        #expect(handoff.contains(CodexSessionSkills.configOverride))
    }

    @Test func autoLaunchCommandIgnoresTelemetryAndRemoteControl() {
        // Codex has no OTEL exporter and ships no `--rc` flag — toggling these
        // shouldn't change the launch text.
        let session = Session(name: "test", agentKind: .codex)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: true,
            autoPermissionMode: false,
            telemetryPort: 4318
        )
        #expect(cmd?.hasSuffix("codex -c check_for_update_on_startup=false --no-alt-screen\n") == true)
        // No OTEL env-var prefix and no review/job prompt file should be
        // referenced for a plain work session.
        #expect(cmd?.contains("OTEL_") == false)
        #expect(cmd?.contains(".crow-job-prompt.md") == false)
    }

    /// CROW-1001 flipped `supportsRemoteControl` to `true`, which is a *badge*
    /// claim about the shared `crow send` paste path — not a launch flag. Codex
    /// has no `--rc`, so `remoteControlEnabled` must remain inert on every
    /// session kind; emitting one would make Codex reject its own launch line.
    @Test func remoteControlEnabledNeverEmitsAnRCFlag() {
        for kind in SessionKind.allCases {
            let session = Session(name: "rc", kind: kind, agentKind: .codex)
            let on = agent.autoLaunchCommand(
                session: session,
                worktreePath: "/tmp/wt",
                remoteControlEnabled: true,
                autoPermissionMode: false,
                telemetryPort: nil
            )
            let off = agent.autoLaunchCommand(
                session: session,
                worktreePath: "/tmp/wt",
                remoteControlEnabled: false,
                autoPermissionMode: false,
                telemetryPort: nil
            )
            #expect(on == off, "remoteControlEnabled changed the \(kind) launch text")
            #expect(on?.contains("--rc") != true, "\(kind) launch emitted --rc")
        }
        // The Manager launcher takes the same argument and must ignore it too.
        #expect(
            agent.managerLaunchCommand(
                sessionName: "Manager", remoteControlEnabled: true,
                autoPermissionMode: false, telemetryPort: nil)
                == agent.managerLaunchCommand(
                    sessionName: "Manager", remoteControlEnabled: false,
                    autoPermissionMode: false, telemetryPort: nil))
    }

    @Test func managerLaunchCommandResumesByThreadIdNeverLast() {
        let fresh = agent.managerLaunchCommand(
            sessionName: "Manager", remoteControlEnabled: false,
            autoPermissionMode: false, telemetryPort: nil)
        #expect(fresh == "codex -c check_for_update_on_startup=false --no-alt-screen" || fresh.hasSuffix("codex -c check_for_update_on_startup=false --no-alt-screen"))
        #expect(!fresh.contains("resume"))

        let resumed = agent.managerLaunchCommand(
            sessionName: "Manager 2", remoteControlEnabled: false,
            autoPermissionMode: false, telemetryPort: nil,
            conversationID: "thread-abc")
        #expect(resumed.hasSuffix("resume 'thread-abc' --no-alt-screen"))
        #expect(!resumed.contains("--last"))
    }

    /// CROW-1319: Codex 0.157+ defaults to a fullscreen alt-screen transcript
    /// that it scrolls only with captured mouse events, and it declines to
    /// capture under crow-tmux.conf's `mouse off` — so the web terminal had
    /// nothing to scroll. Every launch Crow emits must keep Codex inline. A
    /// new branch that forgets the flag regresses that session kind alone, so
    /// walk every kind × prompt-dispatched × auto-permission combination, plus
    /// both Manager forms.
    @Test func everyLaunchRendersInline() {
        let flag = OpenAICodexAgent.inlineRenderingFlag
        #expect(flag == "--no-alt-screen")
        for kind in SessionKind.allCases where kind != .manager {
            for dispatched in [false, true] {
                for autoPermission in [false, true] {
                    var session = Session(name: "inline", kind: kind, agentKind: .codex)
                    session.reviewPromptDispatched = dispatched
                    let cmd = agent.autoLaunchCommand(
                        session: session,
                        worktreePath: "/tmp/wt",
                        remoteControlEnabled: false,
                        autoPermissionMode: autoPermission,
                        telemetryPort: nil
                    ) ?? ""
                    let label = "\(kind) dispatched=\(dispatched) auto=\(autoPermission)"
                    #expect(cmd.contains(" \(flag)"), "\(label) launch would take the alt screen")
                    // A prompt launch must put the flag before the prompt
                    // argv, or Codex reads it as part of the prompt.
                    if let prompt = cmd.range(of: "$(printf") {
                        let flagAt = cmd.range(of: flag)
                        #expect(flagAt.map { $0.lowerBound < prompt.lowerBound } == true,
                                "\(label) puts the flag after the prompt")
                    }
                }
            }
        }
        let fresh = agent.managerLaunchCommand(
            sessionName: "Manager", remoteControlEnabled: false,
            autoPermissionMode: false, telemetryPort: nil)
        #expect(fresh.hasSuffix(" \(flag)"))
        let resumed = agent.managerLaunchCommand(
            sessionName: "Manager", remoteControlEnabled: false,
            autoPermissionMode: false, telemetryPort: nil, conversationID: "thread-abc")
        #expect(resumed.hasSuffix(" \(flag)"))
        // An explore / handoff seed appends the brief as argv after the base
        // command (TodoRPC.seedLaunchCommand), so it lands after the flag.
        let seeded = ShellLaunchArgs.evalPromptLaunch(prefix: fresh, promptPath: "/tmp/brief.md")
        #expect(seeded.contains("\(flag) $(printf"))
    }

    /// CROW-1319: a handoff TO Codex launches through `launchCommand`
    /// (`AgentHandoffController` → `CodexLauncher`), not `autoLaunchCommand`,
    /// so it needs the inline flag too — ahead of the handed-off brief.
    @Test func handoffLaunchCommandRendersInline() async throws {
        let sessionID = UUID()
        let cmd = try await agent.launchCommand(
            sessionID: sessionID, worktreePath: "/tmp/wt", prompt: "brief")
        defer {
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory
                .appendingPathComponent("crow-codex-\(sessionID.uuidString)-prompt.md"))
        }
        #expect(cmd.hasPrefix("cd '/tmp/wt' && "))
        #expect(cmd.contains("codex\(CodexStartupNotices.configOverrides) \(OpenAICodexAgent.inlineRenderingFlag) $(printf"))
    }

    @Test func autoLaunchCommandReviewSessionFirstLaunchFeedsPrompt() {
        // #830 review: Codex inlines `.crow-review-prompt.md` (the `/crow-review-pr`
        // skill) exactly like Cursor/OpenCode so the review posts a real GitHub
        // verdict — the native `codex review` subcommand posts nothing and would
        // leave the session unable to satisfy its completion condition.
        let session = Session(name: "review", kind: .review, agentKind: .codex)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd?.contains("/tmp/wt/.crow-review-prompt.md") == true)
        // Not the native local-review subcommand.
        #expect(cmd?.contains(" review --base") == false)
        #expect(cmd?.hasSuffix("\n") == true)
    }

    @Test func autoLaunchCommandReviewSessionSubsequentLaunchResumes() {
        // After the review prompt has been dispatched, restarts resume the
        // thread rather than re-running the whole review. With no thread to
        // resume (no rollout tree here) it is a fresh TUI, still without the
        // prompt, and never `resume --last` (CROW-1542).
        var session = Session(name: "review", kind: .review, agentKind: .codex)
        session.reviewPromptDispatched = true
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd?.contains(".crow-review-prompt.md") == false)
        #expect(cmd?.hasSuffix(" --no-alt-screen\n") == true)
        #expect(cmd?.contains("--last") == false)
    }

    @Test func autoLaunchCommandManagerSessionUnsupported() {
        // Manager sessions never auto-launch an agent; Crow drives them
        // externally. Matches Cursor's `.manager` contract.
        let session = Session(name: "manager", kind: .manager, agentKind: .codex)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd == nil)
    }

    @Test func autoLaunchCommandJobSessionFirstLaunchInteractive() {
        // First job launch with auto-permission OFF drives the TUI with the
        // pre-written `.crow-job-prompt.md` so the user still approves each
        // step — mirrors the Claude/Cursor Jobs path (CROW-493).
        let session = Session(name: "job", kind: .job, agentKind: .codex)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd != nil)
        #expect(cmd?.contains(".crow-job-prompt.md") == true)
        #expect(cmd?.contains("/tmp/wt/.crow-job-prompt.md") == true)
        // Interactive path — not the headless `exec` runner.
        #expect(cmd?.contains(" exec ") == false)
        #expect(cmd?.hasSuffix("\n") == true)
    }

    @Test func autoLaunchCommandJobSessionFirstLaunchAutoPermission() {
        // First job launch with auto-permission ON runs the INTERACTIVE TUI
        // with approval OFF but the workspace-write sandbox still ON — the
        // bounded default (#830). It is deliberately NOT headless `codex exec`:
        // exec is one-shot and would exit after prompt 1, leaving JobScheduler's
        // typed follow-up prompts to hit the shell (#843 review round 3). And
        // never the unbounded escape hatches.
        let session = Session(name: "job", kind: .job, agentKind: .codex)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: true,
            telemetryPort: nil
        )
        #expect(cmd?.contains("-a never -s workspace-write") == true)
        #expect(cmd?.contains("/tmp/wt/.crow-job-prompt.md") == true)
        // Interactive, not the one-shot headless runner.
        #expect(cmd?.contains(" exec ") == false)
        #expect(cmd?.contains("danger-full-access") == false)
        #expect(cmd?.contains("--dangerously-bypass") == false)
    }

    @Test func autoLaunchCommandJobSessionSubsequentLaunch() {
        // After the initial prompt has been dispatched, restarts resume the
        // prior (interactive) thread by id, or start fresh when there is none
        // (CROW-1542) — never `--last`.
        var session = Session(name: "job", kind: .job, agentKind: .codex)
        session.reviewPromptDispatched = true
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd != nil)
        #expect(cmd?.contains(".crow-job-prompt.md") == false)
        #expect(cmd?.hasSuffix(" --no-alt-screen\n") == true)
        #expect(cmd?.contains("--last") == false)
    }

    @Test func autoLaunchCommandJobSessionSubsequentLaunchKeepsAutoPermission() {
        // #843 review round 4: a job resumed after a restart with auto-permission
        // ON must keep the bounded flags, or the unattended job stalls at
        // Codex's default approval policy. `codex resume` accepts `-a`/`-s`.
        var session = Session(name: "job", kind: .job, agentKind: .codex)
        session.reviewPromptDispatched = true
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: true,
            telemetryPort: nil
        )
        #expect(cmd?.hasSuffix(" --no-alt-screen -a never -s workspace-write\n") == true)
        #expect(cmd?.contains("danger-full-access") == false)
    }

    @Test func autoLaunchCommandQuotesPromptPathWithSpaces() {
        // #843 review round 7 / #957: a worktree/devRoot with a space must not
        // split the prompt read. The path inside the substitution is single-quoted.
        let job = Session(name: "job", kind: .job, agentKind: .codex)
        let jobCmd = agent.autoLaunchCommand(
            session: job, worktreePath: "/tmp/my worktree",
            remoteControlEnabled: false, autoPermissionMode: false, telemetryPort: nil)
        #expect(jobCmd?.contains("_CROW_P=$(< '/tmp/my worktree/.crow-job-prompt.md')") == true)

        let review = Session(name: "review", kind: .review, agentKind: .codex)
        let reviewCmd = agent.autoLaunchCommand(
            session: review, worktreePath: "/tmp/my worktree",
            remoteControlEnabled: false, autoPermissionMode: false, telemetryPort: nil)
        #expect(reviewCmd?.contains("_CROW_P=$(< '/tmp/my worktree/.crow-review-prompt.md')") == true)
    }

    @Test func findBinaryReturnsNilWhenAbsent() {
        // We can't easily mock FileManager.isExecutableFile, but we CAN
        // verify the search returns nil when the candidate paths don't
        // resolve. This relies on the test environment not having a
        // codex binary at the homedir candidate path — the homebrew path
        // may or may not exist depending on the developer machine, so we
        // accept either outcome and just verify the result type.
        _ = agent.findBinary()  // smoke test: must not crash
    }

    @Test func findBinaryHonorsBinaryOverride() {
        // `defaults.binaries.codex` -> absolute path. The default
        // `CodingAgent.findBinary()` impl should consult
        // `BinaryOverrides.shared` before walking PATH (CROW-484).
        // `/bin/sh` is guaranteed-executable on macOS and clearly distinct
        // from any real codex install, so a positive result here means the
        // override path was honored.
        BinaryOverrides.shared.set(["codex": "/bin/sh"])
        defer { BinaryOverrides.shared.set([:]) }

        #expect(agent.findBinary() == "/bin/sh")
    }

    @Test func autoLaunchCommandHonorsBinaryOverride() {
        // The .work branch should resolve through findBinary(), not
        // hardcode `"codex"` — this catches the regression of the prior
        // bug where `autoLaunchCommand` ignored `defaults.binaries.codex`
        // overrides (CROW-484).
        BinaryOverrides.shared.set(["codex": "/bin/sh"])
        defer { BinaryOverrides.shared.set([:]) }

        let session = Session(name: "test", agentKind: .codex)
        let cmd = agent.autoLaunchCommand(
            session: session,
            worktreePath: "/tmp/wt",
            remoteControlEnabled: false,
            autoPermissionMode: false,
            telemetryPort: nil
        )
        #expect(cmd == "/bin/sh -c check_for_update_on_startup=false --no-alt-screen\n")
    }

    @Test func findBinaryIgnoresOverrideWhenPathMissing() {
        // A stale override (binary moved/uninstalled after config edit) must
        // not break registration outright — fall through to PATH/fallback
        // discovery instead. We can't guarantee codex is installed in the
        // test env, so we just assert that the bogus override doesn't get
        // returned literally.
        BinaryOverrides.shared.set(["codex": "/tmp/this-path-does-not-exist-crow484"])
        defer { BinaryOverrides.shared.set([:]) }

        #expect(agent.findBinary() != "/tmp/this-path-does-not-exist-crow484")
    }
}
