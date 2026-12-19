import CrowClaude
import CrowCore
import CrowPersistence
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
/// **Header values don't enter a work session's environment.** They carry the
/// gateway key; Claude Code reads them from the worktree's
/// `.claude/settings.local.json` `env` block
/// (`ClaudeHookConfigWriter.writeGatewayEnv`), exactly as for a terminal
/// session. Nothing here logs a value; callers must not either.
///
/// A review's runner (crow#1635) is the exception: it loads no settings from
/// its clone, which is the PR head, so that file is never read.
/// ``applyReviewGateway(_:resolved:toolEnvScriptPath:)`` puts the resolved
/// headers in its environment instead, with `CLAUDE_ENV_FILE` so the commands
/// the agent runs don't inherit them, as a terminal session's don't.
///
/// Only the terminal launch writes that file today, while the base URL here
/// comes from live config. So if the gateway changes after a session's last
/// terminal launch, its headers and its URL can disagree. The spike always
/// follows a terminal launch; the detached runners (#1618) must write the
/// file themselves before they start a child.
///
/// Every runtime child starts from ``claudeProcessEnvironment(account:base:home:readFile:)``
/// (crow#1616), the same environment `claude auth` and the account probe get:
/// the parent-session, host-terminal and gateway variables removed,
/// `CLAUDE_CODE_ENTRYPOINT=crow`, and `CLAUDE_CONFIG_DIR` for a non-default
/// Claude account.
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

    /// The environment for one session's runtime child. Pure apart from
    /// reading one key of Claude's settings (`readFile`, injectable).
    ///
    /// - Parameters:
    ///   - base: the login-shell environment (`ShellEnvironment.shared.env`).
    ///   - telemetryPort: Crow's OTLP receiver port, nil when it is off.
    ///   - gateway: the session's gateway as configured. It "resolves" exactly
    ///     when `GatewayResolver.resolve` would return non-nil (it isn't empty),
    ///     and the base URL is the configured one, so no header is ever read
    ///     (no `op read`) to build this.
    ///   - account: the Claude account the session runs as (its workspace's
    ///     `CLAUDE_CONFIG_DIR`); the default account when omitted.
    public static func build(
        sessionID: UUID,
        base: [String: String],
        telemetryPort: UInt16?,
        gateway: WorkspaceGateway?,
        account: ClaudeAccount = ClaudeAccounts.account(for: nil, in: []),
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        devRoot: String? = nil,
        readFile: (String) -> Data? = liveReadFile
    ) -> [String: String] {
        var env = claudeProcessEnvironment(account: account, base: base, home: home, readFile: readFile)
        for (key, value) in SessionSurfaceController.artifactsEnv(sessionID: sessionID, devRoot: devRoot) {
            env[key] = value
        }
        if let port = telemetryPort {
            for (key, value) in ClaudeLaunchArgs.telemetryEnv(port: port, sessionID: sessionID) {
                env[key] = value
            }
        }
        // The base has no gateway variable left. Only a resolved gateway sets
        // them, and never its headers.
        if let gateway, !gateway.isEmpty {
            let auto = autoModeServer
            env[baseURLKey] = gateway.baseURL
            env[auto.key] = auto.value
        }
        return env
    }

    /// The environment for `session`, with its gateway found the way its
    /// terminal launch finds it: a Manager's through `managerGatewayMatch`,
    /// any other session's through `workspaceGatewayMatch`. Both read config
    /// only, so this is safe on the MainActor (unlike
    /// `workspaceGatewayResolved`, which runs `op read` per header).
    ///
    /// The Claude account is ``account(for:match:workspaces:loginEnv:home:)``'s.
    /// `workspaces` is read from config when nil.
    @MainActor
    public static func build(
        session: Session,
        sessionService: SessionService?,
        telemetryPort: UInt16?,
        base: [String: String] = ShellEnvironment.shared.env,
        workspaces: [WorkspaceInfo]? = nil,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        readFile: (String) -> Data? = liveReadFile
    ) -> [String: String] {
        let match = session.kind == .manager
            ? sessionService?.managerGatewayMatch(for: session)
            : sessionService?.workspaceGatewayMatch(for: session.id)
        let known = workspaces
            ?? ConfigStore.loadDevRoot().flatMap { ConfigStore.loadConfig(devRoot: $0) }?.workspaces
            ?? []
        return build(
            session: session, match: match, workspaces: known, telemetryPort: telemetryPort, base: base,
            home: home, devRoot: sessionService?.managerDevRoot(), readFile: readFile)
    }

    /// The environment for `session` once the workspace that claims it is
    /// known (`match`, from the same lookup its terminal launch uses). Pure
    /// apart from `readFile`.
    public static func build(
        session: Session,
        match: SessionService.GatewayMatch?,
        workspaces: [WorkspaceInfo],
        telemetryPort: UInt16?,
        base: [String: String],
        home: String,
        devRoot: String? = nil,
        readFile: (String) -> Data? = liveReadFile
    ) -> [String: String] {
        let account = account(for: session.kind, match: match, workspaces: workspaces, loginEnv: base, home: home)
        return build(
            sessionID: session.id, base: base, telemetryPort: telemetryPort, gateway: match?.gateway,
            account: account, home: home, devRoot: devRoot, readFile: readFile)
    }

    /// The Claude account a session's runtime child runs as (crow#1616): the
    /// account of the workspace that claims the session, or the default
    /// account when none does.
    ///
    /// A Manager always runs as the default account, tagged with a workspace
    /// or not. A workspace's `sessionEnv` reaches only the sessions that
    /// `setup.sh` launches into its worktrees, never a Manager's terminal, and
    /// an SDK child must sign in as the same account its terminal would.
    public static func account(
        for kind: SessionKind,
        match: SessionService.GatewayMatch?,
        workspaces: [WorkspaceInfo],
        loginEnv: [String: String],
        home: String
    ) -> ClaudeAccount {
        let accounts = ClaudeAccounts.resolve(workspaces: workspaces, loginEnv: loginEnv, home: home)
        guard kind != .manager else { return ClaudeAccounts.account(for: nil, in: accounts) }
        let workspace = match?.workspaceID.flatMap { id in workspaces.first { $0.id == id } }
        return ClaudeAccounts.account(for: workspace, in: accounts)
    }

    // MARK: - A review runner's gateway (crow#1635)

    /// A review runner's gateway variables, from its resolved gateway (the
    /// headers need `op read`, so `workspaceGatewayResolved` resolves them, on
    /// the launch path only). With one: `ANTHROPIC_BASE_URL`,
    /// `ANTHROPIC_CUSTOM_HEADERS`, `CLAUDE_CODE_AUTO_MODE_SERVER=1` and
    /// `CLAUDE_ENV_FILE` (the tool env script, which unsets the headers ahead
    /// of each Bash tool command, CROW-1484). Without one, all four are
    /// removed. This is the `env` block `writeGatewayEnv` gives a terminal
    /// review in its clone's `settings.local.json`, moved out of the clone:
    /// the key stays out of the runner's start options, Claude Code's command
    /// line and every log.
    ///
    /// Fails open like `writeGatewayEnv`: when the script can't be written,
    /// `CLAUDE_ENV_FILE` is left out and Bash tool commands inherit the
    /// headers, as before CROW-1484.
    public static func applyReviewGateway(
        _ env: inout [String: String], resolved: GatewayResolver.Resolved?, toolEnvScriptPath: String,
        ensureScript: (String) -> Bool = ClaudeToolEnvScript.ensure(at:)
    ) {
        let auto = autoModeServer
        guard let resolved else {
            for key in gatewayVariables { env[key] = nil }
            if let file = env[ClaudeToolEnvScript.envKey], ClaudeToolEnvScript.isCrowScript(file) {
                env[ClaudeToolEnvScript.envKey] = nil
            }
            return
        }
        env[baseURLKey] = resolved.baseURL
        env[customHeadersKey] = resolved.customHeaders
        env[auto.key] = auto.value
        if ensureScript(toolEnvScriptPath) {
            env[ClaudeToolEnvScript.envKey] = toolEnvScriptPath
        } else {
            CrowLog.info("[AgentRuntimeEnvironment] Could not write the tool env script at \(toolEnvScriptPath); "
                + "a review's Bash tool commands will inherit ANTHROPIC_CUSTOM_HEADERS")
        }
    }

    // MARK: - The Claude process environment (crow#1616)

    /// Variables a Claude Code session exports to what it starts. A `claude`
    /// that crowd starts with them would act as part of the session that
    /// started crowd (a developer running a dev build from an agent), so they
    /// are removed. The sidecar's `INHERITED_SESSION_VARS` is the same list;
    /// a test keeps the two equal.
    public static let parentSessionVariables: [String] = [
        "CLAUDECODE",
        "CLAUDE_CODE_SESSION_ID",
        "CLAUDE_CODE_HOST_SESSION_ID",
        "CLAUDE_CODE_CHILD_SESSION",
        "CLAUDE_CODE_SESSION_ATTENDED",
        "CLAUDE_CODE_MESSAGING_SOCKET",
        "CLAUDE_CODE_MESSAGING_TOKEN",
        "CLAUDE_CODE_EXECPATH",
        "CLAUDE_CODE_DESKTOP_APP_VERSION",
        "CLAUDE_EFFORT",
        "CLAUDE_PID",
        "CLAUDE_AGENT_SDK_VERSION",
        "CLAUDE_CODE_CHILD_NOTES_DIR",
        // An Electron parent's: it would make a `node` child run as plain Node
        // flags it never meant to pass.
        "ELECTRON_RUN_AS_NODE",
    ]

    /// Prefixes of variables a host terminal exports to what runs in it, so
    /// that its wrappers can track agents (crow#1797). crowd started from a
    /// cmux terminal inherits `CMUX_SURFACE_ID` and `CMUX_SOCKET_PATH`; with
    /// them cmux's `claude` wrapper (earlier on that terminal's PATH) adds
    /// `--session-id` and `--settings` to every `claude` crowd starts, and
    /// Claude Code refuses `--settings` next to a review's
    /// `--initialize-fields=settings`. Without them the wrapper passes
    /// through. Every variable with one of these prefixes is removed. The
    /// sidecar's `HOST_TERMINAL_VAR_PREFIXES` is the same list; a test keeps
    /// the two equal.
    public static let hostTerminalVariablePrefixes: [String] = ["CMUX_"]

    /// Whether `key` is a host terminal's variable (``hostTerminalVariablePrefixes``).
    public static func isHostTerminalVariable(_ key: String) -> Bool {
        hostTerminalVariablePrefixes.contains { key.hasPrefix($0) }
    }

    /// The variables a Crow gateway sets on a session's `claude`: its base
    /// URL, its header block (which holds the key) and server-side auto mode.
    public static var gatewayVariables: [String] {
        [baseURLKey, customHeadersKey, autoModeServer.key]
    }

    public static let entrypointKey = "CLAUDE_CODE_ENTRYPOINT"
    /// What crowd's Claude processes report as their entrypoint.
    public static let entrypoint = "crow"
    public static let configDirKey = ClaudeAccount.configDirKey

    /// Claude Code's managed settings file on this platform.
    public static var managedSettingsPath: String {
        #if os(macOS)
        "/Library/Application Support/ClaudeCode/managed-settings.json"
        #else
        "/etc/claude-code/managed-settings.json"
        #endif
    }

    /// The settings files that can set the entrypoint, lowest precedence first.
    public static func claudeSettingsPaths(configDir: String) -> [String] {
        [(configDir as NSString).appendingPathComponent("settings.json"), managedSettingsPath]
    }

    public static func liveReadFile(_ path: String) -> Data? { FileManager.default.contents(atPath: path) }

    /// `env.CLAUDE_CODE_ENTRYPOINT` from Claude's settings: later files win,
    /// and a missing or unparsable file is skipped. Only that one key is read;
    /// nothing from the `env` block is ever logged.
    public static func settingsEntrypoint(paths: [String], readFile: (String) -> Data?) -> String? {
        var found: String?
        for path in paths {
            guard let data = readFile(path),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let env = object["env"] as? [String: Any],
                  let value = env[entrypointKey] as? String
            else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { found = trimmed }
        }
        return found
    }

    /// The environment of every `claude` crowd starts for an account: SDK
    /// runners, `claude auth` commands and the account probe.
    ///
    /// - The login-shell environment, with ``parentSessionVariables`` and every
    ///   host-terminal variable (``hostTerminalVariablePrefixes``) removed.
    /// - Without ``gatewayVariables``: those are Crow's gateway's to set, and
    ///   only ``build(sessionID:base:telemetryPort:gateway:account:home:readFile:)``
    ///   sets them, for a session whose gateway resolves, as the terminal launch
    ///   does. So `claude auth` and the probe see the endpoint a runner gets,
    ///   never a login-shell `ANTHROPIC_BASE_URL` no session uses, and the
    ///   gateway's key reaches none of them.
    /// - `CLAUDE_CODE_ENTRYPOINT=crow`, unless Claude's settings set
    ///   `env.CLAUDE_CODE_ENTRYPOINT` (Claude Code reads the entrypoint from
    ///   its process environment, not from settings, so crowd applies it).
    /// - `CLAUDE_CONFIG_DIR` for a non-default account. `HOME` is never
    ///   changed: a different `HOME` hides the macOS Keychain login.
    public static func claudeProcessEnvironment(
        account: ClaudeAccount,
        base: [String: String],
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        readFile: (String) -> Data? = liveReadFile
    ) -> [String: String] {
        var env = base
        for key in parentSessionVariables + gatewayVariables { env[key] = nil }
        for key in env.keys where isHostTerminalVariable(key) { env[key] = nil }
        if let dir = account.configDir { env[configDirKey] = dir }
        let configDir = account.configDir ?? ClaudeAccounts.defaultConfigDir(loginEnv: base, home: home)
        env[entrypointKey] = settingsEntrypoint(paths: claudeSettingsPaths(configDir: configDir), readFile: readFile)
            ?? entrypoint
        return env
    }
}
