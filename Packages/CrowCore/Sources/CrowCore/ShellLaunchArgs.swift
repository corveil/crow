import Foundation

/// Helpers for building shell launch commands Crow pastes into managed tmux
/// panes. Centralized so every `CodingAgent` shares one quoting strategy.
public enum ShellLaunchArgs {
    /// POSIX single-quote escape for paths interpolated into shell commands.
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Backslash-escape the four characters that stay special inside a
    /// double-quoted shell string (`\`, `"`, `$`, backtick).
    ///
    /// ``evalPromptLaunch(prefix:promptPath:endOfOptions:)`` applies it to
    /// every `prefix`, because it wraps the prefix in `eval "…"`. Unescaped, a
    /// `"` (Antigravity's `--settings '{"agentMode":"auto"}'`, CROW-1427)
    /// would end that string early, and a `$(…)` (Antigravity's Remote Control
    /// guard) would run during the double-quote pass instead of inside `eval`
    /// (CROW-1603). After escaping, the double-quote pass hands `eval` exactly
    /// the bare-shell text, so the prefix parses the same as when pasted
    /// directly. Callers pass the bare command; never escape it twice.
    public static func escapeForDoubleQuotes(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            if ch == "\\" || ch == "\"" || ch == "$" || ch == "`" { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// Bash statements that read `promptPath`, then `eval` a command built from
    /// `prefix` (the shell-quoted agent binary plus flags) with the prompt file
    /// contents as the final argv.
    ///
    /// `prefix` is the **bare** shell text, exactly as it would run if pasted
    /// on its own (a Manager's `managerLaunchCommand`, say). It is escaped
    /// here with ``escapeForDoubleQuotes(_:)``, so `"`, `$`, `\` and backtick
    /// in it reach `eval` untouched (CROW-1427, CROW-1603).
    ///
    /// Avoid `"$(cat path)"`, which breaks when the file contains `"` (#957).
    /// macOS bash's `printf %q` emits backslash escapes that must be re-parsed
    /// via `eval` (unlike GNU bash's `$'…'` form). Crow pastes this into the
    /// user's interactive shell (zsh/bash via `crow-shell-wrapper`).
    ///
    /// `endOfOptions` emits a literal `--` before the prompt, so a prompt whose
    /// first character is `-` reaches the binary as an operand instead of being
    /// parsed as a flag. Quoting does **not** cover this: `printf %q` protects the
    /// string from the *shell*, but a leading hyphen is not shell-special and
    /// survives into argv, where an option parser claims it (CROW-968).
    ///
    /// It is **opt-in per agent, not a global default**, because `--` is a
    /// convention rather than a guarantee — this helper is shared by Claude,
    /// Codex, OpenCode and Antigravity, and a parser that treats a bare `--` as a
    /// literal prompt word would silently corrupt every launch. Enable it only for
    /// a CLI whose behaviour has been checked. Verified so far:
    ///
    /// - **Cursor** (`agent`, commander): `agent --list-models --bogus` →
    ///   `error: unknown option '--bogus'`; `agent --list-models -- --bogus`
    ///   parses clean. Enabled at both Cursor call sites.
    /// - **Grok Build** (`grok` 1.0.5, clap): `grok --bogus` → `error:
    ///   unexpected argument '--bogus' found` with tip *"to pass '--bogus' as
    ///   a value, use '-- --bogus'"*. Enabled on the `.work` interactive-seed
    ///   path (`GrokLaunchArgs.interactiveSeedCommand`, CROW-1144).
    /// - **Claude Code** (2.1.296, commander): `--add-dir <directories...>`
    ///   consumes following positionals. `--add-dir /tmp -- BRIEF` leaves
    ///   `BRIEF` as the prompt; so does `--add-dir=/tmp BRIEF`. Enabled on
    ///   the Scratch seed path (CROW-1329), which also emits the `=` form.
    public static func evalPromptLaunch(
        prefix: String,
        promptPath: String,
        endOfOptions: Bool = false
    ) -> String {
        let quotedPath = shellQuote(promptPath)
        let separator = endOfOptions ? "-- " : ""
        let escaped = escapeForDoubleQuotes(prefix)
        return "_CROW_P=$(< \(quotedPath)); eval \"\(escaped) \(separator)$(printf '%q' \"$_CROW_P\")\"\n"
    }
}
