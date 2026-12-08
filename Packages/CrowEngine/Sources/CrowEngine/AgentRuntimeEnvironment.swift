import CrowClaude
import CrowCore
import Foundation

/// The process environment of an Agent SDK runtime child (crow#1615): what the
/// terminal agent's launch gives `claude`, as an environment instead of a typed
/// shell line. The chat spike's sidecar launches with it now, and the detached
/// runners (#1618) reuse it.
///
/// - The login-shell environment, `PATH` included, so the SDK finds what the
///   terminal agent finds.
/// - `CROW_SESSION_ID` and `CROW_ARTIFACTS_DIR`
///   (`SessionSurfaceController.artifactsEnv`, the terminal's own values).
/// - The OTEL variables when Crow's OTLP receiver is up
///   (`ClaudeLaunchArgs.telemetryEnv`, the list `ClaudeCodeAgent` exports).
/// - The gateway rule `ClaudeLaunchArgs.gatewayEnvPrefix` applies:
///   `ANTHROPIC_CUSTOM_HEADERS` is always removed; `ANTHROPIC_BASE_URL` and
///   `CLAUDE_CODE_AUTO_MODE_SERVER=1` are set when the session's gateway
///   resolves, and removed otherwise.
///
/// **Header values never enter this environment.** They carry the gateway key;
/// Claude Code reads them from the worktree's `.claude/settings.local.json`
/// `env` block (`ClaudeHookConfigWriter.writeGatewayEnv`), exactly as for a
/// terminal session. Nothing here logs a value; callers must not either.
///
/// Only the terminal launch writes that file today, while the base URL here
/// comes from live config. So if the gateway changes after a session's last
/// terminal launch, its headers and its URL can disagree. The spike always
/// follows a terminal launch; the detached runners (#1618) must write the
/// file themselves before they start a child.
///
/// The parent-session strip (a crowd that itself runs under Claude Code) stays
/// in the sidecar's `INHERITED_SESSION_VARS` for now; #1616 replaces it.
public enum AgentRuntimeEnvironment {
    /// The gateway's header block, which holds the key.
    public static let customHeadersKey = "ANTHROPIC_CUSTOM_HEADERS"
    public static let baseURLKey = "ANTHROPIC_BASE_URL"

    /// `CLAUDE_CODE_AUTO_MODE_SERVER` and `1`, from the terminal launch's own
    /// assignment so the two can't drift.
    static var autoModeServer: (key: String, value: String) {
        let parts = ClaudeLaunchArgs.autoModeServerAssignment.split(separator: "=", maxSplits: 1)
        return (String(parts[0]), String(parts[1]))
    }

    /// The environment for one session's runtime child. Pure.
    ///
    /// - Parameters:
    ///   - base: the login-shell environment (`ShellEnvironment.shared.env`).
    ///   - telemetryPort: Crow's OTLP receiver port, nil when it is off.
    ///   - gateway: the session's gateway as configured. It "resolves" exactly
    ///     when `GatewayResolver.resolve` would return non-nil (it isn't empty),
    ///     and the base URL is the configured one, so no header is ever read
    ///     (no `op read`) to build this.
    public static func build(
        sessionID: UUID,
        base: [String: String],
        telemetryPort: UInt16?,
        gateway: WorkspaceGateway?
    ) -> [String: String] {
        var env = base
        for (key, value) in SessionSurfaceController.artifactsEnv(sessionID: sessionID) {
            env[key] = value
        }
        if let port = telemetryPort {
            for (key, value) in ClaudeLaunchArgs.telemetryEnv(port: port, sessionID: sessionID) {
                env[key] = value
            }
        }
        env[customHeadersKey] = nil
        let auto = autoModeServer
        if let gateway, !gateway.isEmpty {
            env[baseURLKey] = gateway.baseURL
            env[auto.key] = auto.value
        } else {
            env[baseURLKey] = nil
            env[auto.key] = nil
        }
        return env
    }

    /// The environment for `session`, with its gateway found the way its
    /// terminal launch finds it: a Manager's through `managerGatewayMatch`,
    /// any other session's through `workspaceGatewayMatch`. Both read config
    /// only, so this is safe on the MainActor (unlike
    /// `workspaceGatewayResolved`, which runs `op read` per header).
    @MainActor
    public static func build(
        session: Session,
        sessionService: SessionService?,
        telemetryPort: UInt16?,
        base: [String: String] = ShellEnvironment.shared.env
    ) -> [String: String] {
        let match = session.kind == .manager
            ? sessionService?.managerGatewayMatch(for: session)
            : sessionService?.workspaceGatewayMatch(for: session.id)
        return build(sessionID: session.id, base: base, telemetryPort: telemetryPort, gateway: match?.gateway)
    }
}
