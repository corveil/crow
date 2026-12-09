import CrowCore
import CrowTerminal
import Foundation

/// Routes per-terminal operations to the tmux backend.
///
/// tmux is the only backend (#303), so this is a thin, centralized facade
/// over `TmuxBackend.shared` that keeps call sites readable and gives one
/// place to evolve the policy if another backend is ever added.
@MainActor
public enum TerminalRouter {

    /// Send text to a terminal via the load-buffer + paste-buffer route
    /// (PROD #3) — works for arbitrary payloads; `send-keys -l` would fail
    /// on >10KB strings. Fire-and-forget: a tmux failure is logged, not
    /// thrown. Callers that report delivery to someone use `deliver`.
    public static func send(_ terminal: SessionTerminal, text: String) {
        do {
            try deliver(terminal, text: text)
        } catch {
            CrowLog.info("[TerminalRouter] tmux sendText failed for \(terminal.id): \(error)")
        }
    }

    /// `send`, but a tmux failure is thrown instead of logged. The `send`
    /// RPC uses this so `crow send` and the web Chat view learn the text
    /// never reached the pane, instead of being told `sent: true` (#1437).
    public static func deliver(_ terminal: SessionTerminal, text: String) throws {
        try TmuxBackend.shared.sendText(id: terminal.id, text: text)
    }

    /// Destroy the terminal's tmux window.
    public static func destroy(_ terminal: SessionTerminal) {
        TmuxBackend.shared.destroyTerminal(id: terminal.id)
    }

    /// Mark the terminal as one whose readiness should be tracked.
    /// No-op for tmux: `startReadinessWatch` fires when the binding registers.
    public static func trackReadiness(for terminal: SessionTerminal) {
        // Intentionally empty — readiness is wired at register time.
    }

    /// Whether the terminal's tmux window is alive enough to receive a `send`.
    /// Callers that want to fail-soft when the user hasn't materialized the
    /// terminal yet — e.g. auto-respond and the session-card quick action
    /// buttons — gate on this instead of relying on the send to throw.
    public static func canSend(_ terminal: SessionTerminal) -> Bool {
        TmuxBackend.shared.isRegistered(id: terminal.id)
    }

    /// Live foreground command in `terminal`'s pane, or nil if the window
    /// is not bound / tmux failed. Explore uses this to wait for the agent
    /// TUI before pasting (CROW-1237).
    public static func paneCurrentCommand(_ terminal: SessionTerminal) -> String? {
        TmuxBackend.shared.paneCurrentCommand(id: terminal.id)
    }

    /// The pid of the shell in `terminal`'s pane, or nil if the window is not
    /// bound / tmux failed (crow#1624).
    public static func panePID(_ terminal: SessionTerminal) -> Int32? {
        TmuxBackend.shared.panePID(id: terminal.id)
    }

    /// Live foreground command of every bound terminal, keyed by terminal id,
    /// from one tmux call. Nil when tmux isn't running or the read failed
    /// (CROW-1475).
    public static func paneCurrentCommands() -> [UUID: String]? {
        TmuxBackend.shared.paneCurrentCommands()
    }

    /// Last `linesBack` lines of `terminal`'s pane, without SGR escapes.
    /// Nil when the window is not bound or tmux fails. Extra-Manager handoff
    /// calls this before `destroy` (CROW-1314).
    public static func captureScrollback(_ terminal: SessionTerminal, linesBack: Int = 200) -> String? {
        TmuxBackend.shared.captureScrollback(id: terminal.id, linesBack: linesBack)
    }
}
