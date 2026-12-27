import Foundation
import CrowCore

/// Helpers for building the argument string appended to a `claude` shell invocation.
///
/// Centralized so worker-session launches, the Manager tab, and crow-CLI-spawned
/// terminals all produce consistent flags — and so the logic is independently testable.
public enum ClaudeLaunchArgs {
    /// POSIX single-quote escape for safe interpolation into a shell command line.
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Flags to append after the `claude` binary path.
    ///
    /// Returns a string beginning with a leading space — e.g.
    /// `" --permission-mode auto --rc --name 'Manager'"` — or an empty string
    /// when neither option is enabled. The `--name` flag makes the session show
    /// up with a recognizable label in claude.ai's Remote Control panel.
    ///
    /// - Parameters:
    ///   - remoteControl: Append `--rc` (and `--name …` if `sessionName` is provided).
    ///   - sessionName: Optional label for the remote-control panel.
    ///   - autoPermissionMode: Append `--permission-mode auto`. Used for the Manager
    ///     terminal so orchestration commands (`crow`, `gh`, `git`) can run without
    ///     per-call approval. Requires a supported Claude Code plan and provider.
    ///
    ///     **Not stall-free on Claude Code 2.1.257–2.1.338 (CROW-1176).** Those
    ///     versions asked once before the first file Read outside the working
    ///     directories; 2.1.339 removed that question (#1673), and
    ///     `permissions.blockReadsOutsideWorkingDirectories` still blocks such
    ///     Reads. Do **not** paper over either: `--add-dir` of `$HOME`
    ///     / `$TMPDIR` / sibling checkouts is the too-permissive fake;
    ///     `--dangerously-skip-permissions` / `bypassPermissions` would
    ///     also drop the same-release Containment Escape rule (brittle-reject).
    ///     `--permission-prompts none` (≥ 2.1.259) is the deny-not-allow sibling
    ///     and is **print-mode only** (`claude -p`); Crow launches the interactive
    ///     TUI, so do **not** emit it (CROW-1215). Crow still emits
    ///     `--permission-mode auto` and nothing else.
    ///     When the operator's settings turn on
    ///     `blockReadsOutsideWorkingDirectories`, Crow warns at launch
    ///     (``ClaudeOutsideReadsBlock``, CROW-1527) and still changes nothing.
    ///   - permissionMode: A session's stored permission mode (crow#1624): the
    ///     mode its conversation ran in on the SDK runtime. One of
    ///     ``resumablePermissionModes`` replaces `autoPermissionMode`; anything
    ///     else (nil, unknown, `bypassPermissions`) is ignored.
    public static func argsSuffix(
        remoteControl: Bool,
        sessionName: String?,
        autoPermissionMode: Bool = false,
        permissionMode: String? = nil
    ) -> String {
        var s = ""
        if let mode = permissionMode, resumablePermissionModes.contains(mode) {
            // A fixed allowlist, so the value is a bare word: no quoting needed.
            s += " --permission-mode \(mode)"
        } else if autoPermissionMode {
            // CROW-1176 / CROW-1215: `--permission-mode auto` only. Do not append
            // `--dangerously-skip-permissions`, `bypassPermissions`, a blanket
            // `--add-dir`, or `--permission-prompts none` (print-mode only; would
            // not have converted the 2.1.257–2.1.338 extra-workdir Read stall
            // into a denial, and on Manager a deny of `$HOME`/`$TMPDIR` Reads
            // is worse than a stall).
            s += " --permission-mode auto"
        }
        if remoteControl {
            s += " --rc"
            if let name = sessionName, !name.isEmpty {
                s += " --name \(shellQuote(name))"
            }
        }
        return s
    }

    /// The permission modes a session may be relaunched in from its stored
    /// `agentPermissionMode` (crow#1624). The same list as the SDK runtime's
    /// `AgentRuntimePermissionMode.all` (CrowEngine, which a test keeps equal):
    /// Crow never launches an agent with permissions bypassed.
    public static let resumablePermissionModes: [String] = ["default", "acceptEdits", "plan", "auto", "dontAsk"]

    /// Resume-by-id suffix (CROW-1281). Leading space, or `""` when no id.
    /// Quoted so a hostile/malformed captured id cannot word-split the launch.
    public static func resumeSuffix(_ conversationID: String?) -> String {
        guard let id = HarnessConversationID.sanitize(conversationID) else { return "" }
        return " --resume \(shellQuote(id))"
    }

    /// The flag that loads Crow's session skills (``SessionSkills``, crow#1989),
    /// with a leading space, or `""` when no plugin is installed. Not
    /// `--add-dir`: that also loads a folder's skills, but it makes the folder
    /// one of the session's working directories, which it may write to.
    public static func skillsPluginSuffix(_ pluginDirectory: String?) -> String {
        guard let pluginDirectory, !pluginDirectory.isEmpty else { return "" }
        return " --plugin-dir \(shellQuote(pluginDirectory))"
    }

    /// Shell prefix that applies (or clears) the AI-gateway env vars on the
    /// `claude` launch line (CROW-402). Placed immediately before the `claude`
    /// binary path so it overrides any value exported by the user's `~/.zshrc`
    /// for this invocation.
    ///
    /// Uses `export … &&` (not bare `VAR=val` command-prefix assignments) so it
    /// composes correctly in front of the OTEL `export … &&` prefix that
    /// `ClaudeCodeAgent.autoLaunchCommand` bakes into the launch string — a bare
    /// `VAR=val` prefix would bind only to that following `export` builtin, not to
    /// the eventual `claude` process.
    ///
    /// - `resolved` present → `unset ANTHROPIC_CUSTOM_HEADERS && export ANTHROPIC_BASE_URL='…' CLAUDE_CODE_AUTO_MODE_SERVER=1 && `
    /// - `resolved` nil → `unset ANTHROPIC_BASE_URL ANTHROPIC_CUSTOM_HEADERS && `
    ///   so a no-gateway workspace doesn't inherit a sibling's or `~/.zshrc`'s gateway.
    ///
    /// **The headers never ride this line (CROW-1484).** They carry the gateway
    /// key, and this text is typed into a terminal, so it would land in shell
    /// history and in scrollback. `ANTHROPIC_CUSTOM_HEADERS` comes solely from
    /// the `settings.local.json` `env` block that
    /// ``ClaudeHookConfigWriter/writeGatewayEnv(dirPath:resolved:toolEnvScriptPath:)``
    /// writes, which Claude Code applies at startup. The line still unsets the
    /// variable, so the gateway's base URL is never paired with a stale
    /// `~/.zshrc`-inherited header value.
    ///
    /// Every gateway launch also exports ``autoModeServerAssignment``
    /// (CROW-1426); see there for why it rides the launch line only.
    public static func gatewayEnvPrefix(_ resolved: GatewayResolver.Resolved?) -> String {
        guard let resolved else {
            return "unset ANTHROPIC_BASE_URL ANTHROPIC_CUSTOM_HEADERS && "
        }
        return "unset ANTHROPIC_CUSTOM_HEADERS && export ANTHROPIC_BASE_URL=\(shellQuote(resolved.baseURL)) "
            + autoModeServerAssignment + " && "
    }

    /// Keep auto mode on the **server-side** check behind an LLM gateway
    /// (CROW-1426).
    ///
    /// Claude Code 2.1.319 dropped the local-classifier fallback behind a
    /// gateway: a call the server can't check is asked about or denied. For an
    /// unattended `.job` / `.review` an ask is a prompt nobody answers and a
    /// deny is a silently failed `git push` / `gh pr review`. The Corveil
    /// gateway forwards the check (probed on 2.1.322 — see the matrix's
    /// Auto-permission row), so nothing breaks by default. But a user's shell
    /// can set `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS`, which turns the check
    /// off and leaves only ask/deny; per the 2.1.319 changelog, `=1` keeps it
    /// on regardless. It is classifier auto mode either way, never a bypass.
    ///
    /// **Launch line only**, deliberately not the `settings.local.json` `env`
    /// block: Claude applies settings `env` over the inherited environment, so
    /// an operator whose gateway drops the check can still choose the local
    /// classifier with `CLAUDE_CODE_AUTO_MODE_SERVER=0` in their own
    /// `~/.claude/settings.json`. A Crow-written local-settings value would
    /// outrank theirs. Crow never writes the user's global settings.
    public static let autoModeServerAssignment = "CLAUDE_CODE_AUTO_MODE_SERVER=1"

    /// The OTEL variables a Claude launch carries when Crow's OTLP receiver is
    /// up (#772), in launch-line order. The terminal launch exports them as a
    /// prefix (`ClaudeCodeAgent`); the Agent SDK runtime puts them in its
    /// child's environment (`AgentRuntimeEnvironment`, crow#1615). One list, so
    /// the two can't drift.
    public static func telemetryEnv(port: UInt16, sessionID: UUID) -> [(key: String, value: String)] {
        [
            ("CLAUDE_CODE_ENABLE_TELEMETRY", "1"),
            ("OTEL_METRICS_EXPORTER", "otlp"),
            ("OTEL_LOGS_EXPORTER", "otlp"),
            ("OTEL_EXPORTER_OTLP_PROTOCOL", "http/json"),
            ("OTEL_EXPORTER_OTLP_ENDPOINT", "http://localhost:\(port)"),
            ("OTEL_RESOURCE_ATTRIBUTES", "crow.session.id=\(sessionID.uuidString)"),
        ]
    }
}
