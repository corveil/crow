import Testing
@testable import CrowGrok

@Suite("GrokLaunchArgs")
struct GrokLaunchArgsTests {

    @Test func shellQuoteWrapsAndEscapes() {
        #expect(GrokLaunchArgs.shellQuote("/tmp/p.md") == "'/tmp/p.md'")
        #expect(GrokLaunchArgs.shellQuote("a'b") == "'a'\\''b'")
    }

    @Test func autoPermissionSuffixOffIsEmpty() {
        #expect(GrokLaunchArgs.autoPermissionSuffix(autoPermissionMode: false) == "")
    }

    @Test func autoPermissionSuffixOnIsAlwaysApproveWithDeny() {
        let s = GrokLaunchArgs.autoPermissionSuffix(autoPermissionMode: true)
        #expect(s.contains("--always-approve"))
        #expect(s.contains("--deny 'Bash(rm -rf /)'"))
        #expect(s.contains("--deny 'Bash(rm -rf /*)'"))
        // Canonical flag, not the `--yolo` alias; classifier `auto` is not
        // Claude-equivalent (CROW-1037).
        #expect(!s.contains("--yolo"))
        #expect(!s.contains("--permission-mode auto"))
        #expect(!s.contains("bypassPermissions"))
    }

    @Test func firstLaunchChainedCommandUsesHeadlessThenContinue() {
        let cmd = GrokLaunchArgs.firstLaunchChainedCommand(
            binary: "/opt/homebrew/bin/grok",
            promptPath: "/tmp/wt/.crow-job-prompt.md",
            autoPermissionMode: false
        )
        // `--prompt-file <path>` (not `-p "$(cat …)"`): Grok reads the file, so a
        // large prompt never becomes a giant argv or rides a subshell. Both the
        // binary and the path are shell-quoted so a space can't word-split.
        #expect(cmd == "'/opt/homebrew/bin/grok' --prompt-file '/tmp/wt/.crow-job-prompt.md'"
            + "; '/opt/homebrew/bin/grok' -c\n")
        // Semicolon (not &&) so the TUI opens even if the headless leg fails;
        // never a pipe or a `$(cat …)` subshell.
        #expect(!cmd.contains(" && "))
        #expect(!cmd.contains(" | "))
        #expect(!cmd.contains("$(cat"))
        #expect(!cmd.contains(" -p "))
    }

    @Test func firstLaunchChainedCommandAddsAutoFlagsToBothLegs() {
        let cmd = GrokLaunchArgs.firstLaunchChainedCommand(
            binary: "grok",
            promptPath: "/tmp/p.md",
            autoPermissionMode: true
        )
        // Both the headless leg and the resumed TUI carry `--always-approve`.
        #expect(cmd.contains("'grok' --always-approve"))
        #expect(cmd.contains("--deny 'Bash(rm -rf /)'"))
        #expect(cmd.contains("--deny 'Bash(rm -rf /*)'"))
        // Two occurrences of the flag: flagged headless + flagged resume. The
        // bare `||` fallbacks on each leg carry none.
        let occurrences = cmd.components(separatedBy: "--always-approve").count - 1
        #expect(occurrences == 2)
        // Flag-rejection fallback on BOTH legs (#861 r12-r14): the headless leg
        // (carries the prompt) and the resume leg each fall back to a bare form —
        // gated on clap's exit-2 usage error, so an upstream `--always-approve`/
        // `--deny` rename neither loses the prompt nor strands the resume, while a
        // mid-turn failure or Ctrl-C does NOT trigger a re-run.
        #expect(cmd.contains("--prompt-file '/tmp/p.md' || { [ $? -eq 2 ] && 'grok' --prompt-file '/tmp/p.md'; }"))
        #expect(cmd.contains(" -c || { [ $? -eq 2 ] && 'grok' -c; }\n"))
    }

    @Test func firstLaunchChainedCommandShellQuotesPromptPath() {
        let cmd = GrokLaunchArgs.firstLaunchChainedCommand(
            binary: "grok",
            promptPath: "/tmp/my worktree/.crow-job-prompt.md",
            autoPermissionMode: false
        )
        #expect(cmd.contains("--prompt-file '/tmp/my worktree/.crow-job-prompt.md'"))
    }

    @Test func firstLaunchChainedCommandShellQuotesBinaryPath() {
        // A `defaults.binaries.grok` override with a space must not word-split.
        let cmd = GrokLaunchArgs.firstLaunchChainedCommand(
            binary: "/opt/my tools/grok",
            promptPath: "/tmp/p.md",
            autoPermissionMode: false
        )
        #expect(cmd.hasPrefix("'/opt/my tools/grok' --prompt-file "))
        #expect(cmd.contains("; '/opt/my tools/grok' -c\n"))
    }

    @Test func resumeTUICommandContinuesTheSession() {
        // No auto flags → bare resume, no fallback needed (nothing to reject).
        #expect(GrokLaunchArgs.resumeTUICommand(binary: "grok", autoPermissionMode: false)
            == "'grok' -c\n")
    }

    @Test func resumeTUICommandCarriesAutoForResumedJobs() {
        let cmd = GrokLaunchArgs.resumeTUICommand(binary: "grok", autoPermissionMode: true)
        #expect(cmd.contains("--always-approve"))
        // Every restart of an auto job also gets the exit-2 flag-rejection fallback,
        // so a later upstream flag change can't make each restart die identically.
        #expect(cmd.hasSuffix(" -c || { [ $? -eq 2 ] && 'grok' -c; }\n"))
    }

    @Test func resumeLegFallbackIsExitTwoGated() {
        // No flags → bare resume, no fallback (nothing to reject).
        #expect(GrokLaunchArgs.resumeLeg(bin: "'grok'", flags: "") == "'grok' -c")
        // Flags present → retry bare ONLY on clap's exit-2 usage error, never on a
        // Ctrl-C (130) or other non-zero — so the pane doesn't reopen on quit.
        #expect(GrokLaunchArgs.resumeLeg(bin: "'grok'", flags: " --always-approve")
            == "'grok' --always-approve -c || { [ $? -eq 2 ] && 'grok' -c; }")
    }

    @Test func headlessLegFallbackIsExitTwoGated() {
        // Same exit-2-gated shape for the prompt-consuming leg (#861 r14): a flag
        // rejection still consumes the prompt (at `ask`), but a mid-turn failure
        // does NOT re-run the whole job. No fallback when flags are empty.
        #expect(GrokLaunchArgs.headlessLeg(bin: "'grok'", flags: "", quotedPath: "'/p.md'")
            == "'grok' --prompt-file '/p.md'")
        #expect(GrokLaunchArgs.headlessLeg(bin: "'grok'", flags: " --always-approve", quotedPath: "'/p.md'")
            == "'grok' --always-approve --prompt-file '/p.md' || { [ $? -eq 2 ] && 'grok' --prompt-file '/p.md'; }")
    }

    @Test func bareCommandIsJustTheQuotedBinaryWhenAutoOff() {
        #expect(GrokLaunchArgs.bareCommand(binary: "grok") == "'grok'\n")
        #expect(GrokLaunchArgs.bareCommand(binary: "/opt/my tools/grok") == "'/opt/my tools/grok'\n")
        #expect(GrokLaunchArgs.bareCommand(binary: "grok", autoPermissionMode: false) == "'grok'\n")
    }

    @Test func bareCommandAddsAlwaysApproveAndExitTwoFallback() {
        let cmd = GrokLaunchArgs.bareCommand(binary: "grok", autoPermissionMode: true)
        #expect(cmd.contains("'grok' --always-approve"))
        #expect(cmd.contains("--deny 'Bash(rm -rf /)'"))
        #expect(cmd.contains("--deny 'Bash(rm -rf /*)'"))
        #expect(cmd.hasSuffix(" || { [ $? -eq 2 ] && 'grok'; }\n"))
        #expect(!cmd.contains("--permission-mode auto"))
        #expect(!cmd.contains("--yolo"))
    }

    // MARK: - Interactive .work seed (CROW-1144)

    @Test func argvPromptByteLimitIs128KiB() {
        #expect(GrokLaunchArgs.argvPromptByteLimit == 128 * 1024)
    }

    @Test func promptFitsArgvAcceptsTicketSizedSeeds() {
        #expect(GrokLaunchArgs.promptFitsArgv("do the thing"))
        #expect(GrokLaunchArgs.promptFitsArgv(String(repeating: "a", count: 128 * 1024)))
        #expect(!GrokLaunchArgs.promptFitsArgv(String(repeating: "a", count: 128 * 1024 + 1)))
    }

    @Test func interactiveSeedCommandUsesEvalPositionalWithEndOfOptions() {
        let cmd = GrokLaunchArgs.interactiveSeedCommand(
            binary: "/opt/homebrew/bin/grok",
            promptPath: "/tmp/wt/crow-prompt.md"
        )
        // Prompt stays in the file until the target shell expands it — no
        // `--prompt-file` (that's headless) and no `$(cat …)`. `--` so a
        // hyphen-leading seed isn't parsed as a clap flag (grok 1.0.5).
        #expect(cmd == "_CROW_P=$(< '/tmp/wt/crow-prompt.md'); "
            + "eval \"'/opt/homebrew/bin/grok' -- $(printf '%q' \"$_CROW_P\")\"\n")
        #expect(!cmd.contains("--prompt-file"))
        #expect(!cmd.contains(" -c"))
        #expect(!cmd.contains("$(cat"))
        #expect(!cmd.contains(" -p "))
    }

    @Test func interactiveSeedCommandPutsAutoFlagsBeforeEndOfOptions() {
        let cmd = GrokLaunchArgs.interactiveSeedCommand(
            binary: "grok",
            promptPath: "/tmp/p.md",
            autoPermissionMode: true
        )
        #expect(cmd.contains("eval \"'grok' --always-approve"))
        #expect(cmd.contains("--deny 'Bash(rm -rf /)'"))
        #expect(cmd.contains(" -- $(printf '%q'"))
        #expect(!cmd.contains("--prompt-file"))
    }

    @Test func interactiveSeedCommandShellQuotesBinaryAndPath() {
        let cmd = GrokLaunchArgs.interactiveSeedCommand(
            binary: "/opt/my tools/grok",
            promptPath: "/tmp/my worktree/crow-prompt.md"
        )
        #expect(cmd.contains("_CROW_P=$(< '/tmp/my worktree/crow-prompt.md')"))
        #expect(cmd.contains("eval \"'/opt/my tools/grok' -- "))
    }

    @Test func workSeedCommandPicksInteractiveWhenPromptFits() {
        let cmd = GrokLaunchArgs.workSeedCommand(
            binary: "grok",
            promptPath: "/tmp/p.md",
            promptUTF8Count: 80
        )
        #expect(cmd.contains("_CROW_P=$(< '/tmp/p.md')"))
        #expect(!cmd.contains("--prompt-file"))
        #expect(!cmd.contains(" -c"))
    }

    @Test func workSeedCommandFallsBackToHeadlessWhenPromptExceedsArgv() {
        let cmd = GrokLaunchArgs.workSeedCommand(
            binary: "grok",
            promptPath: "/tmp/p.md",
            promptUTF8Count: GrokLaunchArgs.argvPromptByteLimit + 1
        )
        #expect(cmd == "'grok' --prompt-file '/tmp/p.md'; 'grok' -c\n")
        #expect(!cmd.contains("_CROW_P="))
    }

    // MARK: - Grok Build 2.x ask-mode pin (CROW-1572)

    /// `pinAskMode: false` is the 1.x / unreadable-version path: every builder
    /// must return exactly the line it returned before CROW-1572.
    @Test func pinAskModeFalseIsTodaysLineForEveryBuilder() {
        for auto in [false, true] {
            #expect(GrokLaunchArgs.bareCommand(binary: "grok", autoPermissionMode: auto, pinAskMode: false)
                == GrokLaunchArgs.bareCommand(binary: "grok", autoPermissionMode: auto))
            #expect(GrokLaunchArgs.resumeTUICommand(binary: "grok", autoPermissionMode: auto, pinAskMode: false)
                == GrokLaunchArgs.resumeTUICommand(binary: "grok", autoPermissionMode: auto))
            #expect(GrokLaunchArgs.firstLaunchChainedCommand(
                binary: "grok", promptPath: "/p.md", autoPermissionMode: auto, pinAskMode: false)
                == GrokLaunchArgs.firstLaunchChainedCommand(
                    binary: "grok", promptPath: "/p.md", autoPermissionMode: auto))
            #expect(GrokLaunchArgs.interactiveSeedCommand(
                binary: "grok", promptPath: "/p.md", autoPermissionMode: auto, pinAskMode: false)
                == GrokLaunchArgs.interactiveSeedCommand(
                    binary: "grok", promptPath: "/p.md", autoPermissionMode: auto))
            #expect(GrokLaunchArgs.permissionSuffix(autoPermissionMode: auto, pinAskMode: false)
                == GrokLaunchArgs.autoPermissionSuffix(autoPermissionMode: auto))
        }
        // The literal 1.x lines, pinned.
        #expect(GrokLaunchArgs.bareCommand(binary: "grok", pinAskMode: false) == "'grok'\n")
        #expect(GrokLaunchArgs.resumeTUICommand(binary: "grok", autoPermissionMode: false, pinAskMode: false)
            == "'grok' -c\n")
        #expect(GrokLaunchArgs.firstLaunchChainedCommand(
            binary: "grok", promptPath: "/p.md", autoPermissionMode: false, pinAskMode: false)
            == "'grok' --prompt-file '/p.md'; 'grok' -c\n")
    }

    @Test func askModeFlagIsPermissionModeDefault() {
        #expect(GrokLaunchArgs.askModeFlag == " --permission-mode default")
        #expect(GrokLaunchArgs.permissionSuffix(autoPermissionMode: false, pinAskMode: true)
            == " --permission-mode default")
        // Crow Auto on is the same bounded flags on 2.x: `--always-approve` and
        // `--deny` both still exist and deny still wins.
        #expect(GrokLaunchArgs.permissionSuffix(autoPermissionMode: true, pinAskMode: true)
            == GrokLaunchArgs.autoPermissionSuffix(autoPermissionMode: true))
    }

    /// 2.x Auto off: ask mode, and no fallback. A bare relaunch would open in
    /// Auto-review, which is looser than what Crow asked for.
    @Test func twoXBareCommandAutoOffPinsAskWithoutFallback() {
        #expect(GrokLaunchArgs.bareCommand(binary: "grok", autoPermissionMode: false, pinAskMode: true)
            == "'grok' --permission-mode default\n")
    }

    /// 2.x Auto on: the exit-2 fallback relaunches in ask, never bare.
    @Test func twoXBareCommandAutoOnFallsBackToAsk() {
        let cmd = GrokLaunchArgs.bareCommand(binary: "grok", autoPermissionMode: true, pinAskMode: true)
        #expect(cmd.hasPrefix("'grok' --always-approve --deny "))
        #expect(cmd.hasSuffix(" || { [ $? -eq 2 ] && 'grok' --permission-mode default; }\n"))
    }

    /// The `.review` / Auto-off `.job` shape on 2.x: both legs in ask, so the
    /// resumed TUI's `gh pr review` still waits for a human.
    @Test func twoXChainedCommandAutoOffPinsBothLegs() {
        let cmd = GrokLaunchArgs.firstLaunchChainedCommand(
            binary: "grok", promptPath: "/p.md", autoPermissionMode: false, pinAskMode: true)
        #expect(cmd == "'grok' --permission-mode default --prompt-file '/p.md'"
            + "; 'grok' --permission-mode default -c\n")
    }

    @Test func twoXChainedCommandAutoOnFallsBackToAskOnBothLegs() {
        let cmd = GrokLaunchArgs.firstLaunchChainedCommand(
            binary: "grok", promptPath: "/p.md", autoPermissionMode: true, pinAskMode: true)
        #expect(cmd.contains(" || { [ $? -eq 2 ] && 'grok' --permission-mode default --prompt-file '/p.md'; }"))
        #expect(cmd.hasSuffix(" || { [ $? -eq 2 ] && 'grok' --permission-mode default -c; }\n"))
        #expect(cmd.components(separatedBy: "--always-approve").count - 1 == 2)
    }

    @Test func twoXResumeTUICommandPinsAsk() {
        #expect(GrokLaunchArgs.resumeTUICommand(binary: "grok", autoPermissionMode: false, pinAskMode: true)
            == "'grok' --permission-mode default -c\n")
    }

    /// The flag sits before `--`, so it stays a flag and the seed stays the
    /// positional interactive prompt.
    @Test func twoXInteractiveSeedPutsAskFlagBeforeEndOfOptions() {
        let cmd = GrokLaunchArgs.interactiveSeedCommand(
            binary: "grok", promptPath: "/tmp/p.md", pinAskMode: true)
        #expect(cmd == "_CROW_P=$(< '/tmp/p.md'); "
            + "eval \"'grok' --permission-mode default -- $(printf '%q' \"$_CROW_P\")\"\n")
    }

    @Test func twoXWorkSeedFallbackChainPinsAsk() {
        let cmd = GrokLaunchArgs.workSeedCommand(
            binary: "grok", promptPath: "/tmp/p.md",
            promptUTF8Count: GrokLaunchArgs.argvPromptByteLimit + 1, pinAskMode: true)
        #expect(cmd == "'grok' --permission-mode default --prompt-file '/tmp/p.md'"
            + "; 'grok' --permission-mode default -c\n")
    }

    @Test func legFallbackFlagsNilMeansNoFallback() {
        #expect(GrokLaunchArgs.resumeLeg(bin: "'grok'", flags: " --permission-mode default", fallbackFlags: nil)
            == "'grok' --permission-mode default -c")
        #expect(GrokLaunchArgs.headlessLeg(
            bin: "'grok'", flags: " --permission-mode default", quotedPath: "'/p.md'", fallbackFlags: nil)
            == "'grok' --permission-mode default --prompt-file '/p.md'")
    }
}
