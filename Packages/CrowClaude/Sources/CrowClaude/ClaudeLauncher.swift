import Foundation
import CrowCore

/// Generates prompts and launches Claude Code in terminal sessions.
public actor ClaudeLauncher {
    public init() {}

    /// Generate the initial prompt for Claude Code (same template as /workspace skill).
    /// - Parameters:
    ///   - provider: the **task** provider (where the ticket lives) — drives the
    ///     "study the ticket" fetch command.
    ///   - codeProvider: the **code** provider (where the PR lives) — drives the
    ///     "open a PR/MR" step. Defaults to `provider` when `nil`. For a Jira-task
    ///     + GitHub-code session these differ: the ticket is fetched via the
    ///     Atlassian MCP server while the PR is still opened with `gh` (ADR 0005
    ///     cross-backend pairing; CROW-522 migrated Jira off `acli`).
    public func generatePrompt(
        session: Session,
        worktrees: [SessionWorktree],
        ticketURL: String?,
        provider: Provider?,
        codeProvider: Provider? = nil,
        customInstructions: String? = nil
    ) -> String {
        // Plan mode is set by the `--permission-mode plan` flag in setup.sh's
        // launch_claude(); do not prepend `/plan` here — that token is parsed
        // as a slash command by the receiving session. See issue #313.
        var lines: [String] = []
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
            lines.append("IMPORTANT: All gh/glab commands MUST use dangerouslyDisableSandbox: true. They will fail with TLS certificate errors otherwise. Do NOT attempt sandboxed first.")

            switch provider {
            case .github:
                lines.append("")
                lines.append("```bash")
                lines.append("gh issue view \(url) --comments")
                lines.append("```")
            case .gitlab:
                lines.append("")
                lines.append("```bash")
                lines.append("glab issue view \(url) --comments")
                lines.append("```")
            case .jira:
                lines.append("")
                if let key = Validation.jiraKey(from: url) {
                    lines.append("Fetch this work item via the **`jira` MCP server** (available in this session): call `jira_get_issue` for key `\(key)`. Use the `jira_*` MCP tools — not `acli` — for any Jira create/assign/transition/comment as well.")
                } else {
                    lines.append("URL: \(url) — fetch it via the `jira` MCP server (`jira_get_issue`).")
                }
            case nil:
                lines.append("URL: \(url)")
            }
        }

        lines.append("")
        lines.append("## Instructions")
        lines.append("1. Study the ticket thoroughly — use dangerouslyDisableSandbox: true for ALL gh/glab commands")
        lines.append("2. Create an implementation plan")
        lines.append("3. Implement the plan")
        lines.append("4. Commit the changes with a descriptive message")
        lines.append("5. Push the branch to origin")

        let ticketIsPR = ticketURL.map(Self.isPullRequestURL) ?? false
        if ticketIsPR {
            lines.append("6. The ticket is itself a pull/merge request — pushing the branch updates it; do not open a new one")
        } else {
            appendOpenPRStep(
                to: &lines,
                provider: codeProvider ?? provider,
                ticketNumber: session.ticketNumber,
                hasTicket: ticketURL != nil
            )
        }

        if let instructions = customInstructions,
           !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append("## Custom Instructions")
            lines.append("")
            lines.append(instructions)
        }

        return lines.joined(separator: "\n")
    }

    /// Append the final "open a PR/MR" instruction, branching on provider.
    private func appendOpenPRStep(
        to lines: inout [String],
        provider: Provider?,
        ticketNumber: Int?,
        hasTicket: Bool
    ) {
        let suffix = hasTicket ? " linked to the ticket" : ""
        // The same body the first prompt asks for (StartWorkPrompt, step 6).
        // The file is named for the session, as there: a shared name can post
        // another session's body (CROW-1543).
        let file = "$TMPDIR/pr-body-$CROW_SESSION_ID.md"
        let body = "Write its body to `\(file)` first (this session's own file: every session shares `$TMPDIR`): what changed and why, and how you verified it (the commands you ran and what they showed)."
        let closing = ticketNumber.map {
            " End it with `Closes #\($0)` if merging finishes everything the ticket asks for; if something is left for after the merge, with `Part of #\($0)` and what is left."
        } ?? ""
        switch provider {
        case .github:
            lines.append("6. Open a pull request\(suffix). \(body)\(closing)")
            lines.append("")
            lines.append("```bash")
            lines.append("gh pr create --title \"<summary>\" --body-file \"\(file)\" --base main")
            lines.append("```")
        case .gitlab:
            lines.append("6. Open a merge request\(suffix). \(body)\(closing)")
            lines.append("")
            lines.append("```bash")
            lines.append("glab mr create --title \"<summary>\" --description \"$(cat \"\(file)\")\" --target-branch main")
            lines.append("```")
        case .jira, nil:
            // Task-only code providers shouldn't reach here — a Jira-tasked
            // session resolves its `codeProvider` to GitHub/GitLab. Fall back to
            // a generic instruction if it does.
            lines.append("6. Open a pull request\(suffix). \(body)")
        }
    }

    /// True when the URL points at a pull/merge request rather than an issue.
    private static func isPullRequestURL(_ url: String) -> Bool {
        url.contains("/pull/") || url.contains("/merge_requests/")
    }


    /// Write prompt to temp file and return the launch command. `skillsPlugin`
    /// is the folder of Crow's session skills (crow#1989), nil for none.
    public func launchCommand(
        sessionID: UUID, worktreePath: String, prompt: String, skillsPlugin: String? = nil
    ) throws -> String {
        let tmpDir = FileManager.default.temporaryDirectory
        let promptPath = tmpDir.appendingPathComponent("rmide-\(sessionID.uuidString)-prompt.md")
        try prompt.write(to: promptPath, atomically: true, encoding: .utf8)
        // Restrict prompt file to owner-only access
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: promptPath.path)
        return "cd \(Self.shellEscape(worktreePath)) && "
            + ShellLaunchArgs.evalPromptLaunch(
                prefix: "claude" + ClaudeLaunchArgs.skillsPluginSuffix(skillsPlugin),
                promptPath: promptPath.path).trimmingCharacters(in: .newlines) + "\n"
    }

    /// Escape a string for safe inclusion in a shell command by wrapping in single quotes.
    private static func shellEscape(_ str: String) -> String {
        // Replace each single quote with: end-quote, escaped-quote, start-quote
        let escaped = str.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}
