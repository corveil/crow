import Foundation

/// The files outside a session's worktree that a Codex session relies on,
/// whichever runtime starts it (crow#1872):
///
/// - `{devRoot}/AGENTS.md` (``CodexScaffolder``), Codex's `CLAUDE.md`;
/// - Crow's session skills in Codex's plugin cache (``CodexSessionSkills``);
/// - the hook subsystem switched on in `<codexHome>/config.toml`
///   (``CodexHookConfigWriter/installGlobalTomlConfig(codexHome:)``), so a
///   worktree's `.codex/hooks.json` loads;
/// - the user's Claude MCP servers mirrored into the same file
///   (``CodexMCPWriter``), when `defaults.mirrorClaudeMCPToCodex` is on.
///
/// crowd's boot scaffold runs this once for every terminal Codex session, and
/// an SDK Codex session's launch preparation runs it again before its runner
/// starts, so the two runtimes see the same files. Every step is idempotent
/// and append-only where the user's own config is concerned.
public enum CodexSharedSetup {
    /// Run each step, handing it to `attempt` with a label so a failure is
    /// logged and the next step still runs. Returns the MCP servers newly
    /// mirrored (none when mirroring is off or nothing was missing).
    ///
    /// `devRoot` nil skips `AGENTS.md` and the skills: there is no folder to
    /// write the first to or read the second from.
    @discardableResult
    public static func install(
        devRoot: String?,
        codexHome: String,
        mirrorClaudeMCP: Bool,
        claudeJSONPath: String? = nil,
        attempt: (String, () throws -> Void) -> Void
    ) -> [String] {
        if let devRoot {
            attempt("Codex scaffold") { try CodexScaffolder.scaffold(devRoot: devRoot) }
            attempt("Codex session skills") { try CodexSessionSkills.install(devRoot: devRoot, codexHome: codexHome) }
        }
        attempt("Codex config.toml") { try CodexHookConfigWriter.installGlobalTomlConfig(codexHome: codexHome) }
        var added: [String] = []
        if mirrorClaudeMCP {
            attempt("Codex MCP mirror") {
                added = try CodexMCPWriter.installMCPConfig(codexHome: codexHome, claudeJSONPath: claudeJSONPath)
            }
        }
        return added
    }

    /// The boot log's line for servers ``install(devRoot:codexHome:mirrorClaudeMCP:claudeJSONPath:attempt:)``
    /// mirrored, nil when none were.
    public static func mirrorLogLine(added: [String], codexHome: String) -> String? {
        guard !added.isEmpty else { return nil }
        return "Codex MCP mirror: added \(added.count) server(s) [\(added.joined(separator: ", "))] from "
            + "~/.claude.json into \(codexHome)/config.toml — any configured env values (e.g. API tokens) were "
            + "copied. Set defaults.mirrorClaudeMCPToCodex = false to opt out."
    }
}
