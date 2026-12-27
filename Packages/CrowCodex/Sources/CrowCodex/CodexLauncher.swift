import Foundation
import CrowCore

/// Generates initial prompts for OpenAI Codex sessions. Mirrors the shape of
/// `ClaudeLauncher` but emits Codex-flavored content — no `/plan` slash
/// command, no `dangerouslyDisableSandbox` directives, plan-first preamble.
///
/// Phase C MVP launches `codex` bare (the user types into the TUI), so this
/// type isn't wired into the auto-launch path yet. Phase D will use it for a
/// Codex-flavored `crow-workspace` skill.
public actor CodexLauncher {
    public init() {}

    public func generatePrompt(
        session: Session,
        worktrees: [SessionWorktree],
        ticketURL: String?,
        provider: Provider?,
        codeProvider: Provider? = nil
    ) -> String {
        var lines: [String] = []
        lines.append("Before editing anything, sketch a brief plan covering:")
        lines.append("- The files you'll touch and why")
        lines.append("- Any migrations or cascading updates")
        lines.append("- How you'll verify the change")
        lines.append("Then proceed once the approach is clear.")
        lines.append("")
        lines.append("# Workspace Context")
        lines.append("")
        lines.append("| Repository | Path | Branch | Description |")
        lines.append("|------------|------|--------|-------------|")

        for wt in worktrees {
            lines.append("| \(wt.repoName) | \(wt.worktreePath) | \(wt.branch) | |")
        }

        if let url = ticketURL {
            lines.append("")
            lines.append("## Ticket")
            lines.append("")

            switch provider {
            case .github:
                lines.append("```bash")
                lines.append("gh issue view \(url) --comments")
                lines.append("```")
            case .gitlab:
                lines.append("```bash")
                lines.append("glab issue view \(url) --comments")
                lines.append("```")
            case .jira:
                if let key = Validation.jiraKey(from: url) {
                    lines.append("```bash")
                    lines.append("acli jira workitem view \(key) --fields summary,status,description,comment")
                    lines.append("```")
                } else {
                    lines.append("URL: \(url)")
                }
            case nil:
                lines.append("URL: \(url)")
            }
        }

        lines.append("")
        lines.append("## Instructions")
        lines.append("1. Study the ticket thoroughly")
        lines.append("2. Create an implementation plan")

        return lines.joined(separator: "\n")
    }

    /// Write `prompt` to a temp file and return the launch command.
    /// `skillsOverride` is ``CodexSessionSkills/launchOverride(codexHome:)``.
    public func launchCommand(
        sessionID: UUID, worktreePath: String, prompt: String,
        gatewayRoute: CodexGatewayArgs.Route? = nil,
        skillsOverride: String = ""
    ) throws -> String {
        let tmpDir = FileManager.default.temporaryDirectory
        let promptPath = tmpDir.appendingPathComponent("crow-codex-\(sessionID.uuidString)-prompt.md")
        try prompt.write(to: promptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: promptPath.path)
        return "cd \(Self.shellEscape(worktreePath)) && "
            + ShellLaunchArgs.evalPromptLaunch(
                // Inline rendering, like every other Codex launch (CROW-1319).
                // CROW-1410 startup-notice and CROW-1407 gateway overrides
                // sit right after the binary.
                prefix: "\(OpenAICodexAgent.launchPrefix(binary: nil, gatewayRoute: gatewayRoute))\(skillsOverride) \(OpenAICodexAgent.inlineRenderingFlag)",
                promptPath: promptPath.path).trimmingCharacters(in: .newlines) + "\n"
    }

    private static func shellEscape(_ str: String) -> String {
        let escaped = str.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}
