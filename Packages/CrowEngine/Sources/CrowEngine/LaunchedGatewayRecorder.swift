import Foundation
import CrowCore

// CROW-1423: records the gateway each agent launch actually went out with, at
// the moment Crow types the launch line. Always on (one in-memory write and a
// store save per launch), so turning debug mode on shows real launch states
// at once; only *showing* it is gated by debug mode.
extension SessionService {
    /// Persist ``Session/launchedGateway`` for one launch of `agentKind`.
    ///
    /// `launchText` is the exact text typed into the pane. It may hold a
    /// credential (a single-header `ANTHROPIC_CUSTOM_HEADERS`, a Codex key
    /// export), so it is only parsed for the base URL and never stored or
    /// logged. `cwd` is where Claude reads `.claude/settings.local.json`.
    @MainActor
    func recordLaunchedGateway(sessionID: UUID, agentKind: AgentKind, launchText: String, cwd: String?) {
        // Only Claude reads the settings `env` block; don't open a file that
        // can hold a resolved credential for any other harness.
        let settings = agentKind != .claudeCode ? nil : cwd.flatMap {
            try? Data(contentsOf: URL(fileURLWithPath: $0)
                .appendingPathComponent(".claude", isDirectory: true)
                .appendingPathComponent("settings.local.json"))
        }
        let record = LaunchedGateway.record(launchText: launchText, agentKind: agentKind, settingsJSON: settings)
        guard let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        appState.sessions[idx].launchedGateway = record
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                data.sessions[i].launchedGateway = record
            }
        }
        CrowLog.info("[SessionService] Launched \(agentKind.rawValue) for session \(sessionID.uuidString): gateway \(record.via.rawValue)\(record.baseURL.map { " -> \($0)" } ?? "")")
    }

    /// Persist ``SessionTerminal/launchedAgentKind`` for a launch typed into
    /// `terminalID` (CROW-1540), so a relaunch restarts the same agent.
    @MainActor
    func recordLaunchedAgentKind(_ kind: AgentKind, terminalID: UUID, sessionID: UUID) {
        if let idx = appState.terminals[sessionID]?.firstIndex(where: { $0.id == terminalID }) {
            guard appState.terminals[sessionID]?[idx].launchedAgentKind != kind else { return }
            appState.terminals[sessionID]?[idx].launchedAgentKind = kind
        }
        store.mutate { data in
            if let i = data.terminals.firstIndex(where: { $0.id == terminalID }) {
                data.terminals[i].launchedAgentKind = kind
            }
        }
    }

    /// The agent to relaunch in `terminal` (CROW-1540): the one Crow last
    /// launched there, else the session's configured kind.
    nonisolated static func relaunchAgentKind(terminal: SessionTerminal?, session: Session) -> AgentKind {
        terminal?.launchedAgentKind ?? session.agentKind
    }
}
