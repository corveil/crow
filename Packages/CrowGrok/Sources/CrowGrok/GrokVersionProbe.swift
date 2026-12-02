import Foundation
import CrowCore

/// Decides whether the installed `grok` is a Grok Build **2.x unified** build,
/// on which Crow pins its non-Auto launches to ask mode (CROW-1572).
///
/// ## Why this is version-gated
///
/// Grok Build 2.0 (the `unified` channel, 2.0.5 on 2026-11-30) opens a new
/// interactive TUI in **Auto-review**, a classifier that runs the tool calls
/// it judges safe and asks about the rest. Re-probed on `grok 2.0.7
/// (11c359439e88, public 1.0.98) [unified]` in a private tmux server: a bare
/// `grok` shows `Auto · auto-review` in the composer border, and `grok
/// --permission-mode default` shows no mode badge (ask). Its bundled
/// permissions guide says the same: *"A TUI session starts in this mode when
/// no flag, `[ui] permission_mode`, user/managed Claude `defaultMode:
/// bypassPermissions`, or remote default sets one"*. That last clause also
/// means a user's `~/.claude/settings.json` `defaultMode: bypassPermissions`
/// starts a bare Grok TUI in always-approve.
///
/// Crow's launch lines assumed a bare `grok` is Grok's ask policy. That
/// assumption is what keeps Crow Auto *off* human-gated, and it is what makes a
/// `.review`'s final `gh pr review` a human approval in the resumed TUI. So on
/// 2.x, a launch with Crow Auto off carries an explicit `--permission-mode
/// default`, which beats every one of those defaults (*"CLI overrides config
/// for that process"*).
///
/// ## Why 1.x keeps today's line
///
/// The operator brief for CROW-1572 pins legacy Grok to its exact current
/// launch line and hook file. Crow's pin is grok 1.0.5, which has no
/// Auto-review. The legacy 1.0.9x line *does* ship the same Auto-review
/// default (2.0.7 is built from 1.0.98's commit), so a legacy user past
/// roughly 1.0.9x has the same gap. That is recorded in the harness matrix as
/// a follow-up rather than fixed here.
///
/// ## Fail-closed
///
/// Every uncertain answer (no binary, spawn failure, timeout, unparseable
/// banner) yields "not 2.x", which is today's launch line. Pre-releases of
/// 2.0.0 don't qualify (`AgentSemVer` orders them below the release).
public enum GrokVersionProbe {
    /// First Grok Build release Crow treats as the unified 2.x build. Upstream
    /// shipped 2.0.5 first; any 2.x is the unified harness.
    public static let minimumUnifiedVersion = AgentSemVer(2, 0, 0)

    /// Flag Crow passes `grok` to read its version. Cheap and side-effect-free
    /// (clap prints and exits before any config, auth or leader work).
    static let versionArgument = "--version"

    /// The probe's verdict plus what it saw, so boot can log *why*.
    public struct PermissionPin: Sendable, Equatable {
        /// Whether launches with Crow Auto off should carry
        /// `--permission-mode default` (`GrokLaunchArgs.askModeFlag`).
        public let pinsAskMode: Bool
        /// The parsed version, or `nil` when the banner couldn't be read.
        public let detected: AgentSemVer?

        /// Fail-closed verdict for "we never got to ask": no Grok registered,
        /// or no binary resolved.
        public static let unpinned = PermissionPin(pinsAskMode: false, detected: nil)

        /// One line for the daemon boot log, naming the version and the pin.
        public var logLine: String {
            guard let detected else {
                return "launch lines unchanged (version unreadable; ask-mode pin needs >= \(minimumUnifiedVersion.displayString))"
            }
            return pinsAskMode
                ? "non-Auto launches pinned to --permission-mode default (grok \(detected.displayString) >= \(minimumUnifiedVersion.displayString), TUI default is Auto-review)"
                : "launch lines unchanged (grok \(detected.displayString) < \(minimumUnifiedVersion.displayString))"
        }
    }

    /// The pure decision, split out from the subprocess so the gate is unit
    /// tested without a `grok` on the box. `output` is the merged
    /// stdout+stderr of `grok --version`: `grok 2.0.7 (11c359439e88, public
    /// 1.0.98) [unified]` on 2.x, `grok 1.0.98 (11c359439e88)` or `grok 1.0.67
    /// (2fe064390d07) [stable]` on legacy. `""` (spawn failure or timeout)
    /// parses to `nil` and keeps today's line.
    static func decide(versionOutput output: String) -> PermissionPin {
        guard let version = AgentSemVer.firstToken(in: output) else { return .unpinned }
        return PermissionPin(
            pinsAskMode: version >= minimumUnifiedVersion,
            detected: version)
    }

    /// Run `grok --version` at `binaryPath` and decide.
    ///
    /// Reuses `BinaryIdentityProbe.run`, which hard-bounds the subprocess: this
    /// runs on the daemon boot path, so a `grok` that hangs must not stall
    /// startup. Probed **once at boot**, like agent availability and
    /// `CodexVersionProbe`, so upgrading `grok` under a running `crowd` needs a
    /// daemon restart to take effect.
    public static func probe(
        binaryPath: String,
        runner: any ShellRunner = ProcessShellRunner(),
        timeoutNanos: UInt64 = BinaryIdentityProbe.defaultTimeoutNanos
    ) async -> PermissionPin {
        let output = await BinaryIdentityProbe.run(
            binaryPath, versionArgument, runner: runner, timeoutNanos: timeoutNanos)
        return decide(versionOutput: output)
    }
}
