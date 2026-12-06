import CrowCore
import CrowIPC
import Foundation

/// The CLI `send` RPC's agent-pane check (CROW-1540).
///
/// A managed terminal's pane is the agent's until the agent exits; then it is
/// a shell, and typed text runs as a command (backticks are command
/// substitution). MCP `send_prompt` refuses outright through
/// ``MCPAgentPaneCheck``; the CLI path is looser on purpose:
///
/// - text for the agent is refused at a shell unless the caller passed
///   `allow_shell` (`crow send --allow-shell`);
/// - a *bare* agent launch (`crow send … "claude --continue"`, the documented
///   recovery: the agent's binary, its flags, at most a `resume`/`continue`
///   subcommand, no shell metacharacters) goes into a shell as a launch.
///   Text that merely starts with an agent's name (`claude the failure is in
///   \`swift test\``) is prose, and is refused like any other. Into a pane an
///   agent already owns, launch text is sent as plain text and never
///   prepared as a launch;
/// - when tmux can't say what the pane runs, the text is sent, as before.
///
/// Plain (unmanaged) terminals aren't checked: typing into a Shell tab is the
/// point of one.
enum EngineSendPaneGuard {
    /// How the text goes in.
    enum Decision {
        /// Typed as is.
        case send
        /// An agent launch into a shell: hooks are written and the launch
        /// recorded first.
        case launch(any CodingAgent)
    }

    static let shellRefusal =
        "The agent isn't running: its pane is at a shell. Relaunch it, or pass --allow-shell to type into the shell anyway."

    static func decide(
        text: String, session: Session, terminal: SessionTerminal,
        paneCommand: String?, allowShell: Bool
    ) throws -> Decision {
        let agent = launchAgent(for: text, session: session, terminal: terminal)
        guard let command = paneCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
              !command.isEmpty else {
            CrowLog.info("[Crow] crow send to \(terminal.id): tmux didn't report what the pane runs; sending without the agent check")
            return agent.map { .launch($0) } ?? .send
        }
        if AgentReadiness.paneIsShell(command) {
            if let agent, isBareLaunch(text, agent: agent) { return .launch(agent) }
            if allowShell {
                CrowLog.info("[Crow] crow send to \(terminal.id): pane is at \(command); typing into it (allow_shell)")
                return agent.map { .launch($0) } ?? .send
            }
            CrowLog.info("[Crow] crow send to \(terminal.id) refused: pane is at \(command)")
            throw RPCError.applicationError(shellRefusal)
        }
        if let agent {
            CrowLog.info("[Crow] crow send to \(terminal.id): \(command) owns the pane, so this \(agent.kind.rawValue) launch text goes in as plain text")
        }
        return .send
    }

    /// The agent `text` launches, if it launches one: the session's kind
    /// first, then the terminal's last launched kind, then any registered
    /// agent.
    static func launchAgent(
        for text: String, session: Session, terminal: SessionTerminal
    ) -> (any CodingAgent)? {
        var candidates: [any CodingAgent] = []
        for kind in [session.agentKind, terminal.launchedAgentKind].compactMap({ $0 }) {
            if let agent = AgentRegistry.shared.agent(for: kind),
               !candidates.contains(where: { $0.kind == agent.kind }) {
                candidates.append(agent)
            }
        }
        for agent in AgentRegistry.shared.allAgents()
        where !candidates.contains(where: { $0.kind == agent.kind }) {
            candidates.append(agent)
        }
        return candidates.first { AgentLaunch.commandLaunchesAgent(text, agent: $0) }
    }

    /// Subcommands a recovery launch may name (`codex resume --last`).
    static let launchSubcommands: Set<String> = ["resume", "continue"]

    /// Whether `text` is nothing but a launch of `agent` that is safe to type
    /// into a shell without `allow_shell`: one line; optional
    /// `[export] NAME=value &&` prefixes; then the agent's binary (bare or as a
    /// path), at most one `resume`/`continue` subcommand, and flags, each
    /// optionally followed by one value. No quotes, globs, redirects, pipes,
    /// separators or substitutions outside the prefixes. Prose that starts
    /// with the agent's name has a run of plain words, and fails.
    static func isBareLaunch(_ text: String, agent: any CodingAgent) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.contains("\n"), !line.contains("\r") else { return false }
        var segments = line.components(separatedBy: " && ")
        let command = segments.removeLast()
        for prefix in segments where !isAssignment(prefix) { return false }

        let forbidden = CharacterSet(charactersIn: "`$;&|<>()[]{}*?!#~'\"\\")
        guard command.rangeOfCharacter(from: forbidden) == nil else { return false }
        let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let binary = words.first,
              agent.binaryTokens.contains((binary as NSString).lastPathComponent) else { return false }
        var previousWasFlag = false
        for (index, word) in words.dropFirst().enumerated() {
            if word.hasPrefix("-") {
                previousWasFlag = !word.contains("=")
            } else if index == 0, launchSubcommands.contains(word) {
                previousWasFlag = false
            } else if previousWasFlag {
                previousWasFlag = false  // the flag's value
            } else {
                return false
            }
        }
        return true
    }

    /// `NAME=value` or `export NAME=value`, the value bare or single-quoted
    /// with nothing that substitutes inside it.
    private static func isAssignment(_ segment: String) -> Bool {
        let pattern = #"^\s*(export\s+)?[A-Za-z_][A-Za-z0-9_]*=('[^']*'|[A-Za-z0-9_@%+=:,./-]*)\s*$"#
        return segment.range(of: pattern, options: .regularExpression) != nil
    }
}
