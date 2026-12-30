import CrowClaude
import CrowCodex
import CrowCore
import CrowIPC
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
/// Every Claude runtime child starts from ``claudeProcessEnvironment(account:base:home:readFile:)``
/// (crow#1616), the same environment `claude auth` and the account probe get:
/// the parent-session, host-terminal and gateway variables removed,
/// `CLAUDE_CODE_ENTRYPOINT=crow`, and `CLAUDE_CONFIG_DIR` for a non-default
/// Claude account.
///
/// A Codex session's runner (crow#1872) starts from
/// ``codexProcessEnvironment(sessionID:base:devRoot:)`` instead: the same
/// removals, `CROW_SESSION_ID` and `CROW_ARTIFACTS_DIR`, and none of the
/// variables crowd adds for Claude. Its gateway key goes in by
/// ``applyCodexGateway(_:key:sessionID:crowVersion:)`` on the launch path.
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
        var env = build(
            session: session, match: match, workspaces: known, telemetryPort: telemetryPort, base: base,
            home: home, devRoot: sessionService?.managerDevRoot(), readFile: readFile)
        // A Manager's commits carry its trailer in any repo (crow#2089).
        env.merge(sessionService?.managerCommitEnvironment(for: session, base: env) ?? [:]) { _, new in new }
        return env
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
        switch session.agentKind {
        case .codex: return codexProcessEnvironment(sessionID: session.id, base: base, devRoot: devRoot)
        case .openCode, .grok, .antigravity: return relayProcessEnvironment(sessionID: session.id, base: base, devRoot: devRoot)
        default: break
        }
        let account = account(for: session.kind, match: match, workspaces: workspaces, loginEnv: base, home: home)
        return build(
            sessionID: session.id, base: base, telemetryPort: telemetryPort, gateway: match?.gateway,
            account: account, home: home, devRoot: devRoot, readFile: readFile)
    }

    // MARK: - A Codex runner (crow#1872)

    /// The variables a routed Codex runner carries for its gateway: the key,
    /// and the values of `X-Crow-Version` and `X-Crow-Session`. Its thread's
    /// provider names them in `env_http_headers` (ADR 0030, ADR 0042).
    public static let codexGatewayVariables: [String] = [
        CodexGatewayArgs.keyEnvVar, CodexGatewayArgs.crowVersionEnvVar, CodexGatewayArgs.crowSessionEnvVar,
    ]

    /// The secrets crowd puts in a Codex runner's environment. `codex
    /// app-server` passes its whole environment to the commands it runs, so
    /// the runner adds each to its thread's `shell_environment_policy.exclude`
    /// (ADR 0042, decision 3), sent as the `exclude_env` start option. Every
    /// secret ``applyCodexGateway(_:key:sessionID:crowVersion:)`` sets must be
    /// here; a test pins the two together.
    public static let codexSecretVariables: [String] = [CodexGatewayArgs.keyEnvVar]

    /// The environment of a Codex session's runner: `base` (crowd's own
    /// environment with the login shell's `PATH`, `ShellEnvironment.shared.env`)
    /// with the parent-session, host-terminal and gateway variables (Claude's
    /// and Codex's) removed, and `CROW_SESSION_ID` and `CROW_ARTIFACTS_DIR`,
    /// as its terminal gets them. crowd adds no OTEL variables (Codex has no
    /// OTLP exporter Crow drives) and none of the ones it adds for Claude
    /// (`CLAUDE_CODE_ENTRYPOINT`, `CLAUDE_CONFIG_DIR`, the gateway's
    /// `ANTHROPIC_*`); any other variable in `base` passes through, whatever
    /// its name. `CODEX_HOME` is `base`'s, the folder
    /// `prepareCodexRuntimeLaunch` writes trust, the hooks feature and the MCP
    /// mirror to (`CodexHome.path`), so the runner's Codex reads what crowd
    /// prepared.
    public static func codexProcessEnvironment(
        sessionID: UUID, base: [String: String], devRoot: String? = nil
    ) -> [String: String] {
        var env = base
        for key in parentSessionVariables + gatewayVariables + codexGatewayVariables { env[key] = nil }
        for key in env.keys where isHostTerminalVariable(key) { env[key] = nil }
        for (key, value) in SessionSurfaceController.artifactsEnv(sessionID: sessionID, devRoot: devRoot) {
            env[key] = value
        }
        return env
    }

    /// A Codex runner's gateway variables: with `key` (its gateway routes
    /// Codex), the key and the two Crow header values, as the terminal's
    /// `CodexGatewayArgs.keyExportPrefix` exports them; without, all three
    /// removed. A key with a control character goes in empty, as on the
    /// terminal path: Codex then omits the header and Corveil refuses loudly.
    /// Never logged.
    public static func applyCodexGateway(
        _ env: inout [String: String], key: String?, sessionID: UUID,
        crowVersion: String? = CrowVersionHeader.current
    ) {
        guard let key else {
            for name in codexGatewayVariables { env[name] = nil }
            return
        }
        let safe = key.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil ? key : ""
        env[CodexGatewayArgs.keyEnvVar] = safe
        env[CodexGatewayArgs.crowVersionEnvVar] = crowVersion
        env[CodexGatewayArgs.crowSessionEnvVar] = CrowSessionHeader.value(for: sessionID)
    }

    /// A Codex runner's own `start` options for its workspace's `gateway`
    /// (crow#1872): `exclude_env`, the secrets crowd may put in its
    /// environment, which the runner keeps out of every command Codex runs
    /// (ADR 0042, decision 3); and `gateway` (``codexGatewayOption(_:)``)
    /// when that gateway routes Codex. Pure: the key is never in them.
    ///
    /// A review's (crow#1875) also carry `review_isolation: true`
    /// (``ReviewSDKLaunch/codexIsolationOption``): its thread keeps the clone
    /// an untrusted project with no project docs, so Codex loads none of the
    /// PR's `.codex/`, hooks or `AGENTS.md`.
    public static func codexStartOptions(gateway: WorkspaceGateway?, review: Bool = false) -> [String: JSONValue] {
        var options: [String: JSONValue] = ["exclude_env": .array(codexSecretVariables.map { .string($0) })]
        if case .success(let route) = CodexGatewayArgs.runtimeRoute(for: gateway) {
            options["gateway"] = codexGatewayOption(route)
        }
        if review { options[ReviewSDKLaunch.codexIsolationOption] = .bool(true) }
        return options
    }

    /// The `gateway` start option for a Codex runner whose gateway routes it
    /// (ADR 0042, decision 3): the `crow-corveil` provider entry the runner
    /// puts in its thread's `config`, with ADR 0030's fields. `upstream` is
    /// the gateway's `codexUpstream` as configured; the runner resolves
    /// `auto` with Codex's `account/read` and sends the result as
    /// `X-Corveil-Upstream`. `env_http_headers` names variables in the
    /// runner's environment, never their values: the key is never here.
    public static func codexGatewayOption(_ route: CodexGatewayArgs.RuntimeRoute) -> JSONValue {
        .object([
            "provider": .string(CodexGatewayArgs.providerID),
            "name": .string("Corveil"),
            "base_url": .string(route.baseURL),
            "wire_api": .string("responses"),
            "requires_openai_auth": .bool(true),
            "upstream": .string(route.upstream.rawValue),
            "env_http_headers": .object([
                CodexGatewayArgs.keyHeader: .string(CodexGatewayArgs.keyEnvVar),
                CrowVersionHeader.name: .string(CodexGatewayArgs.crowVersionEnvVar),
                CrowSessionHeader.name: .string(CodexGatewayArgs.crowSessionEnvVar),
            ]),
        ])
    }

    // MARK: - A runner that relays to the gateway: OpenCode (crow#2037), Grok Build (crow#2042)

    /// The environment of an OpenCode, a Grok Build or an Antigravity session's runner: as
    /// ``codexProcessEnvironment(sessionID:base:devRoot:)``, and like it with
    /// no gateway variable, Claude's or Crow's, until
    /// ``applyCodexGateway(_:key:sessionID:crowVersion:)`` puts Crow's in for a
    /// session its gateway routes. The runner points OpenCode at Crow's
    /// database and folder itself (`opencodeServerEnv`), so nothing here
    /// names them; Grok Build runs on the user's own `GROK_HOME`, and
    /// Antigravity on their own `~/.gemini`, with no relay (crow#2044).
    public static func relayProcessEnvironment(
        sessionID: UUID, base: [String: String], devRoot: String? = nil
    ) -> [String: String] {
        codexProcessEnvironment(sessionID: sessionID, base: base, devRoot: devRoot)
    }

    /// The agents whose runner reaches the gateway through a relay of its own,
    /// by the name a refusal calls them; nil for any other agent.
    public static func relayAgentName(_ agent: AgentKind) -> String? {
        switch agent {
        case .openCode: "OpenCode"
        case .grok: "Grok Build"
        default: nil
        }
    }

    /// Where such a session's gateway sends it (crow#2037, ADR 0050
    /// decision 4; crow#2042): nowhere, when its workspace has none; else through the
    /// relay in its runner, at `baseURL`; or nowhere Crow can prove, which
    /// refuses the start. It never goes straight to a vendor in silence.
    public enum RelayRoute: Equatable, Sendable {
        case none
        case gateway(baseURL: String)
        case refused(String)
    }

    /// The route for `gateway`, read from config only; `agent` is the name a
    /// refusal uses (``relayAgentName(_:)``). It needs no opt-in, unlike Codex
    /// (`codexUpstream`): Codex keeps its own sign-in behind the gateway,
    /// while OpenCode and Grok Build run on the gateway's models with the
    /// gateway's key, as Claude Code does.
    public static func relayRoute(for gateway: WorkspaceGateway?, agent: String) -> RelayRoute {
        guard let gateway, !gateway.isEmpty else { return .none }
        guard CodexGatewayArgs.keyHeaderName(in: gateway) != nil else {
            return .refused(
                "Its workspace's gateway has no \(CodexGatewayArgs.keyHeaderNames.joined(separator: " or ")) header, so "
                    + "Crow has no key to send \(agent) through it with, and doesn't send it past the gateway.")
        }
        guard let base = CodexGatewayArgs.responsesBaseURL(gateway.baseURL),
              base.wholeMatch(of: /https?:\/\/[^\s"@?#]+/) != nil else {
            return .refused("Its workspace's gateway base URL isn't an http(s) address Crow can send \(agent) to.")
        }
        return .gateway(baseURL: base)
    }

    /// Why `agent` can't start with `environment`, whose key
    /// ``applyCodexGateway(_:key:sessionID:crowVersion:)`` set: a gateway Crow
    /// can't route it through, or a key that couldn't be read. Nil with no
    /// gateway, or with one and its key.
    public static func relayRefusal(
        for gateway: WorkspaceGateway?, agent: String, environment: [String: String]
    ) -> String? {
        switch relayRoute(for: gateway, agent: agent) {
        case .none: return nil
        case .refused(let why): return why
        case .gateway:
            guard (environment[CodexGatewayArgs.keyEnvVar] ?? "").isEmpty else { return nil }
            return "Crow couldn't read its workspace's gateway key, and doesn't send \(agent) past the gateway."
        }
    }

    /// Why `agent` can't run in a workspace with this gateway at all, nil when
    /// it can or there is none (crow#2044). Antigravity takes only a gateway
    /// that speaks Gemini's format, which Crow has no relay for, and a command
    /// `agy` runs can read a key `agy` was given (crow#2043). It is refused
    /// rather than sent past the gateway.
    public static func noRouteRefusal(for gateway: WorkspaceGateway?, agent: AgentKind) -> String? {
        guard agent == .antigravity, let gateway, !gateway.isEmpty else { return nil }
        return "Its workspace sends agents through a gateway. Crow can't send Antigravity through one yet, and doesn't "
            + "send it past the gateway. Use another agent, or a workspace without a gateway."
    }

    /// An Antigravity runner's own `start` options (crow#2044): `exclude_env`,
    /// as Codex's. It runs no review, and never gets a gateway.
    public static func antigravityStartOptions() -> [String: JSONValue] {
        ["exclude_env": .array(codexSecretVariables.map { .string($0) })]
    }

    /// An OpenCode runner's own `start` options for its workspace's `gateway`:
    /// `exclude_env`, as Codex's, and `gateway` when there is one to route
    /// through. Pure: the key is never in them. A review's (crow#2039) also
    /// carry `review_isolation: true`, Codex's option: the runner keeps the
    /// clone's config out, checks that nothing of it loaded, and refuses the
    /// review if anything did.
    public static func opencodeStartOptions(gateway: WorkspaceGateway?, review: Bool = false) -> [String: JSONValue] {
        var options: [String: JSONValue] = ["exclude_env": .array(codexSecretVariables.map { .string($0) })]
        if case .gateway(let baseURL) = relayRoute(for: gateway, agent: "OpenCode") {
            options["gateway"] = relayGatewayOption(baseURL)
        }
        if review { options[ReviewSDKLaunch.codexIsolationOption] = .bool(true) }
        return options
    }

    /// A Grok Build runner's own `start` options (crow#2042): as OpenCode's,
    /// with no review, which it doesn't run. The key is never in them.
    public static func grokStartOptions(gateway: WorkspaceGateway?) -> [String: JSONValue] {
        var options: [String: JSONValue] = ["exclude_env": .array(codexSecretVariables.map { .string($0) })]
        if case .gateway(let baseURL) = relayRoute(for: gateway, agent: "Grok Build") {
            options["gateway"] = relayGatewayOption(baseURL)
        }
        return options
    }

    /// The `gateway` start option of a runner that relays: where, never the key.
    private static func relayGatewayOption(_ baseURL: String) -> JSONValue {
        .object([
            "provider": .string(CodexGatewayArgs.providerID), "name": .string("Corveil"), "base_url": .string(baseURL),
        ])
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
