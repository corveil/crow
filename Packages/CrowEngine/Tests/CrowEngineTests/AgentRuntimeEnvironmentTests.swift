import CrowAntigravity
import CrowClaude
import CrowCodex
import CrowCore
import CrowGrok
import CrowIPC
import CrowOpenCode
import CrowPersistence
import Foundation
import Testing

@testable import CrowEngine

/// The Agent SDK runtime child's environment (crow#1615): the terminal launch's
/// session variables, OTEL variables and gateway rule, as a process
/// environment. Pure: no process, no config on disk.
@Suite("AgentRuntimeEnvironment")
struct AgentRuntimeEnvironmentTests {
    static let session = UUID(uuidString: "6FC520BF-2E48-4EA8-9346-1A211D6C9221")!
    static let gateway = WorkspaceGateway(
        baseURL: "https://gw.example.test", customHeaders: ["Authorization": "op://vault/item/key"])
    static let otelKeys = [
        "CLAUDE_CODE_ENABLE_TELEMETRY", "OTEL_METRICS_EXPORTER", "OTEL_LOGS_EXPORTER",
        "OTEL_EXPORTER_OTLP_PROTOCOL", "OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_RESOURCE_ATTRIBUTES",
    ]

    /// The runner environment with no machine state read: a fixed home, and
    /// no Claude settings file (ADR 0012).
    static func runner(
        base: [String: String], telemetryPort: UInt16?, gateway: WorkspaceGateway?
    ) -> [String: String] {
        AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: base, telemetryPort: telemetryPort, gateway: gateway,
            home: "/Users/op", readFile: Self.none)
    }

    /// A parent environment that carries everything the builder must replace.
    static let parent: [String: String] = [
        "PATH": "/opt/homebrew/bin:/usr/bin",
        "HOME": "/Users/op",
        "ANTHROPIC_CUSTOM_HEADERS": "Authorization: Bearer sk-citadel-TESTTESTTEST",
        "ANTHROPIC_BASE_URL": "https://stale.example.test",
        "CLAUDE_CODE_AUTO_MODE_SERVER": "1",
        "CROW_SESSION_ID": "someone-else",
    ]

    @Test("The login-shell environment carries through, with this session's Crow variables")
    func sessionVariables() {
        let env = Self.runner(base: Self.parent, telemetryPort: nil, gateway: nil)
        #expect(env["PATH"] == "/opt/homebrew/bin:/usr/bin")
        #expect(env["HOME"] == "/Users/op")
        #expect(env["CROW_SESSION_ID"] == Self.session.uuidString)
        #expect(env["CROW_ARTIFACTS_DIR"] == ArtifactPaths.dir(sessionID: Self.session).path)
        // The terminal's own values, not a copy that could drift.
        for (key, value) in SessionSurfaceController.artifactsEnv(sessionID: Self.session) {
            #expect(env[key] == value)
        }
    }

    @Test("OTEL on: the six variables ClaudeCodeAgent exports; off: none added")
    func telemetry() {
        let on = Self.runner(base: [:], telemetryPort: 4318, gateway: nil)
        #expect(on["CLAUDE_CODE_ENABLE_TELEMETRY"] == "1")
        #expect(on["OTEL_METRICS_EXPORTER"] == "otlp")
        #expect(on["OTEL_LOGS_EXPORTER"] == "otlp")
        #expect(on["OTEL_EXPORTER_OTLP_PROTOCOL"] == "http/json")
        #expect(on["OTEL_EXPORTER_OTLP_ENDPOINT"] == "http://localhost:4318")
        #expect(on["OTEL_RESOURCE_ATTRIBUTES"] == "crow.session.id=\(Self.session.uuidString)")

        let off = Self.runner(base: [:], telemetryPort: nil, gateway: nil)
        for key in Self.otelKeys { #expect(off[key] == nil, "\(key)") }
    }

    @Test("The OTEL list is the one the terminal launch line exports")
    func telemetryMatchesTheTerminal() {
        let env = Self.runner(base: [:], telemetryPort: 4318, gateway: nil)
        let prefix = ClaudeLaunchArgs.telemetryEnv(port: 4318, sessionID: Self.session)
            .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        for key in Self.otelKeys {
            #expect(prefix.contains("\(key)=\(env[key] ?? "<missing>")"), "\(key)")
        }
    }

    @Test("Gateway resolved: base URL and server-side auto mode set; headers removed")
    func gatewayResolved() {
        let env = Self.runner(base: Self.parent, telemetryPort: nil, gateway: Self.gateway)
        #expect(env["ANTHROPIC_BASE_URL"] == "https://gw.example.test")
        #expect(env["CLAUDE_CODE_AUTO_MODE_SERVER"] == "1")
        #expect(env["ANTHROPIC_CUSTOM_HEADERS"] == nil)
        // No header value — configured or inherited — is anywhere in it.
        #expect(!env.values.contains { $0.contains("op://") || $0.contains("sk-citadel") })
        // The same value the terminal line exports.
        #expect(ClaudeLaunchArgs.gatewayEnvPrefix(GatewayResolver.Resolved(baseURL: "https://gw.example.test", customHeaders: ""))
            .contains("CLAUDE_CODE_AUTO_MODE_SERVER=\(env["CLAUDE_CODE_AUTO_MODE_SERVER"] ?? "")"))
    }

    @Test("Gateway not resolved: base URL, auto mode and headers all removed")
    func gatewayNotResolved() {
        for gateway in [nil, WorkspaceGateway(baseURL: " ", customHeaders: [:])] as [WorkspaceGateway?] {
            let env = Self.runner(base: Self.parent, telemetryPort: nil, gateway: gateway)
            #expect(env["ANTHROPIC_BASE_URL"] == nil)
            #expect(env["CLAUDE_CODE_AUTO_MODE_SERVER"] == nil)
            #expect(env["ANTHROPIC_CUSTOM_HEADERS"] == nil)
        }
    }

    @Test("A gateway resolves exactly when GatewayResolver.resolve would")
    func resolvesLikeTheResolver() {
        let headersOnly = WorkspaceGateway(baseURL: "", customHeaders: ["X-Org": "acme"])
        for gateway in [Self.gateway, headersOnly, WorkspaceGateway(baseURL: "", customHeaders: [:])] {
            let resolved = GatewayResolver.resolve(gateway, crowVersion: nil, resolveSecret: { _ in nil })
            let env = Self.runner(base: [:], telemetryPort: nil, gateway: gateway)
            #expect(env["ANTHROPIC_BASE_URL"] == resolved?.baseURL)
        }
    }

    @Test("With no SessionService, the session builder treats the gateway as unresolved")
    @MainActor
    func sessionBuilderWithoutService() {
        let session = Session(name: "w", kind: .work, agentKind: .claudeCode)
        let env = AgentRuntimeEnvironment.build(
            session: session, sessionService: nil, telemetryPort: 9, base: Self.parent,
            workspaces: [], home: "/Users/op", readFile: Self.none)
        #expect(env["CROW_SESSION_ID"] == session.id.uuidString)
        #expect(env["OTEL_EXPORTER_OTLP_ENDPOINT"] == "http://localhost:9")
        #expect(env["ANTHROPIC_BASE_URL"] == nil && env["ANTHROPIC_CUSTOM_HEADERS"] == nil)
    }

    // MARK: - The Claude process environment (crow#1616)

    /// Everything a parent Claude Code session (or an Electron parent) exports.
    static let parentSession: [String: String] = Dictionary(
        uniqueKeysWithValues: AgentRuntimeEnvironment.parentSessionVariables.map { ($0, "parent") })

    /// Reads only inside `dir`, so the machine's own managed settings can't
    /// change a result.
    static func reader(inside dir: String) -> (String) -> Data? {
        { path in path.hasPrefix(dir) ? FileManager.default.contents(atPath: path) : nil }
    }

    static let defaultAccount = ClaudeAccounts.account(for: nil, in: [])
    static func none(_ path: String) -> Data? { nil }

    @Test("Every parent-session variable is removed, and ELECTRON_RUN_AS_NODE with them")
    func stripList() {
        let names = AgentRuntimeEnvironment.parentSessionVariables
        for name in [
            "CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_HOST_SESSION_ID", "CLAUDE_CODE_CHILD_SESSION",
            "CLAUDE_CODE_SESSION_ATTENDED", "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN",
            "CLAUDE_CODE_EXECPATH", "CLAUDE_CODE_DESKTOP_APP_VERSION", "CLAUDE_EFFORT", "CLAUDE_PID",
            "CLAUDE_AGENT_SDK_VERSION", "CLAUDE_CODE_CHILD_NOTES_DIR", "ELECTRON_RUN_AS_NODE",
        ] {
            #expect(names.contains(name), "\(name)")
        }
        #expect(!names.contains("CLAUDE_CODE_ENTRYPOINT"))
        #expect(!names.contains("CLAUDE_CONFIG_DIR"))
        var base = Self.parentSession
        base["PATH"] = "/usr/bin"
        let env = AgentRuntimeEnvironment.claudeProcessEnvironment(
            account: Self.defaultAccount, base: base, home: "/Users/op", readFile: Self.none)
        for name in names { #expect(env[name] == nil, "\(name)") }
        #expect(env["PATH"] == "/usr/bin")
        // The runtime child's builder starts from the same environment.
        let runner = AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: base, telemetryPort: nil, gateway: nil,
            home: "/Users/op", readFile: Self.none)
        for name in names { #expect(runner[name] == nil, "\(name)") }
        #expect(runner["CLAUDE_CODE_ENTRYPOINT"] == "crow")
    }

    @Test("A host terminal's variables never reach a claude crowd starts (crow#1797)")
    func hostTerminalVariablesRemoved() {
        #expect(AgentRuntimeEnvironment.hostTerminalVariablePrefixes == ["CMUX_"])
        var base = Self.parentSession
        base["PATH"] = "/Applications/cmux.app/Contents/Resources/bin:/usr/bin"
        base["CMUX_SURFACE_ID"] = "surface-1"
        base["CMUX_SOCKET_PATH"] = "/tmp/cmux.sock"
        base["CMUX_WORKSPACE_ID"] = "w"
        base["XCMUX_KEEP"] = "kept"
        let env = AgentRuntimeEnvironment.claudeProcessEnvironment(
            account: Self.defaultAccount, base: base, home: "/Users/op", readFile: Self.none)
        #expect(env.keys.filter { $0.hasPrefix("CMUX_") }.isEmpty)
        #expect(env["XCMUX_KEEP"] == "kept", "only the prefix counts")
        #expect(env["PATH"] == base["PATH"])
        let runner = AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: base, telemetryPort: nil, gateway: nil,
            home: "/Users/op", readFile: Self.none)
        #expect(runner.keys.filter { $0.hasPrefix("CMUX_") }.isEmpty)
    }

    /// crowd launches a detached runner as `systemd-run --user --scope … node`
    /// with the runner's environment, while it probes `systemd-run` with its
    /// own. The user manager is reached through these two, so the runner's
    /// environment must keep them for the launch to work wherever the probe did.
    @Test("The user-bus variables systemd-run --user needs reach the runner's environment")
    func userBusVariablesKept() {
        var base = Self.parentSession
        base["PATH"] = "/usr/bin"
        base["XDG_RUNTIME_DIR"] = "/run/user/1000"
        base["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=/run/user/1000/bus"
        let runner = AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: base, telemetryPort: nil, gateway: nil,
            home: "/Users/op", readFile: Self.none)
        #expect(runner["XDG_RUNTIME_DIR"] == "/run/user/1000")
        #expect(runner["DBUS_SESSION_BUS_ADDRESS"] == "unix:path=/run/user/1000/bus")
    }

    @Test("A login-shell gateway's variables never reach claude auth or the probe; an API key does")
    func gatewayVariablesRemoved() {
        let base = Self.parent.merging(["ANTHROPIC_API_KEY": "sk-ant-test"]) { $1 }
        let env = AgentRuntimeEnvironment.claudeProcessEnvironment(
            account: Self.defaultAccount, base: base, home: "/Users/op", readFile: Self.none)
        for key in AgentRuntimeEnvironment.gatewayVariables { #expect(env[key] == nil, "\(key)") }
        #expect(AgentRuntimeEnvironment.gatewayVariables.count == 3)
        // The runner gets the same account environment, so they agree on it.
        #expect(env["ANTHROPIC_API_KEY"] == "sk-ant-test")
        let runner = Self.runner(base: base, telemetryPort: nil, gateway: nil)
        #expect(runner["ANTHROPIC_API_KEY"] == "sk-ant-test" && runner["ANTHROPIC_BASE_URL"] == nil)
    }

    @Test("The entrypoint is crow, replacing a parent session's")
    func entrypointDefault() {
        let env = AgentRuntimeEnvironment.claudeProcessEnvironment(
            account: Self.defaultAccount, base: ["CLAUDE_CODE_ENTRYPOINT": "cli"], home: "/Users/op",
            readFile: Self.none)
        #expect(env["CLAUDE_CODE_ENTRYPOINT"] == "crow")
    }

    @Test("env.CLAUDE_CODE_ENTRYPOINT in the account's settings.json wins; bad files are skipped")
    func entrypointFromSettings() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1616-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = dir.appendingPathComponent("settings.json")
        let account = ClaudeAccount(id: "dir-test", configDir: dir.path, workspaces: ["W"])

        try Data(#"{"env":{"CLAUDE_CODE_ENTRYPOINT":"my-entry","ANTHROPIC_API_KEY":"sk-test"}}"#.utf8)
            .write(to: settings)
        let env = AgentRuntimeEnvironment.claudeProcessEnvironment(
            account: account, base: [:], home: "/Users/op", readFile: Self.reader(inside: dir.path))
        #expect(env["CLAUDE_CODE_ENTRYPOINT"] == "my-entry")
        // Only that one key is read: nothing else from the env block leaks in.
        #expect(env["ANTHROPIC_API_KEY"] == nil)

        for bad in ["not json", #"{"env":{"CLAUDE_CODE_ENTRYPOINT":7}}"#, #"{"env":"x"}"#, "{}"] {
            try Data(bad.utf8).write(to: settings)
            let env = AgentRuntimeEnvironment.claudeProcessEnvironment(
                account: account, base: [:], home: "/Users/op", readFile: Self.reader(inside: dir.path))
            #expect(env["CLAUDE_CODE_ENTRYPOINT"] == "crow", "\(bad)")
        }

        // The default account reads <login CLAUDE_CONFIG_DIR or ~/.claude>/settings.json.
        try Data(#"{"env":{"CLAUDE_CODE_ENTRYPOINT":"from-home"}}"#.utf8).write(to: settings)
        let viaLogin = AgentRuntimeEnvironment.claudeProcessEnvironment(
            account: Self.defaultAccount, base: ["CLAUDE_CONFIG_DIR": dir.path], home: "/nowhere",
            readFile: Self.reader(inside: dir.path))
        #expect(viaLogin["CLAUDE_CODE_ENTRYPOINT"] == "from-home")
    }

    @Test("Managed settings come after the user's, so they win")
    func managedSettingsWin() {
        let user = "/cfg/settings.json"
        let managed = AgentRuntimeEnvironment.managedSettingsPath
        #expect(AgentRuntimeEnvironment.claudeSettingsPaths(configDir: "/cfg") == [user, managed])
        let files: [String: String] = [
            user: #"{"env":{"CLAUDE_CODE_ENTRYPOINT":"user"}}"#,
            managed: #"{"env":{"CLAUDE_CODE_ENTRYPOINT":"managed"}}"#,
        ]
        let read: (String) -> Data? = { files[$0].map { Data($0.utf8) } }
        #expect(AgentRuntimeEnvironment.settingsEntrypoint(paths: [user, managed], readFile: read) == "managed")
        #expect(AgentRuntimeEnvironment.settingsEntrypoint(paths: [user, "/missing"], readFile: read) == "user")
        #expect(AgentRuntimeEnvironment.settingsEntrypoint(paths: [], readFile: read) == nil)
    }

    @Test("A non-default account sets CLAUDE_CONFIG_DIR and never HOME; the default leaves both alone")
    func configDir() {
        let base = ["HOME": "/Users/op", "CLAUDE_CONFIG_DIR": "/Users/op/.claude-login"]
        let other = ClaudeAccount(id: "dir-x", configDir: "/Users/op/.claude-work", workspaces: ["Work"])
        let env = AgentRuntimeEnvironment.claudeProcessEnvironment(
            account: other, base: base, home: "/Users/op", readFile: Self.none)
        #expect(env["CLAUDE_CONFIG_DIR"] == "/Users/op/.claude-work")
        #expect(env["HOME"] == "/Users/op")

        let dflt = AgentRuntimeEnvironment.claudeProcessEnvironment(
            account: Self.defaultAccount, base: base, home: "/Users/op", readFile: Self.none)
        #expect(dflt["CLAUDE_CONFIG_DIR"] == "/Users/op/.claude-login")
        #expect(dflt["HOME"] == "/Users/op")

        // The runtime child gets the account's dir too.
        let runner = AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: base, telemetryPort: nil, gateway: nil, account: other,
            home: "/Users/op", readFile: Self.none)
        #expect(runner["CLAUDE_CONFIG_DIR"] == "/Users/op/.claude-work")
        #expect(runner["HOME"] == "/Users/op")
    }

    // MARK: - Which account a session runs as (crow#1616)

    static let devRoot = "/Users/op/Dev"

    /// "Work" has its own Claude config dir and a gateway; "Plain" has neither.
    static func accountConfig() -> AppConfig {
        var config = AppConfig()
        config.workspaces = [
            WorkspaceInfo(
                name: "Work", sessionEnv: ["CLAUDE_CONFIG_DIR": "~/.claude-work"],
                gateway: WorkspaceGateway(baseURL: "https://gw.example.test/v1", customHeaders: [:])),
            WorkspaceInfo(name: "Plain"),
        ]
        return config
    }

    @Test("With no SessionService no workspace claims the session, so it runs as the default account")
    @MainActor
    func unclaimedSessionIsDefault() {
        let session = Session(name: "w", kind: .work, agentKind: .claudeCode)
        let env = AgentRuntimeEnvironment.build(
            session: session, sessionService: nil, telemetryPort: nil, base: ["HOME": "/Users/op"],
            workspaces: Self.accountConfig().workspaces, home: "/Users/op", readFile: Self.none)
        #expect(env["CLAUDE_CONFIG_DIR"] == nil)
        #expect(env["CLAUDE_CODE_ENTRYPOINT"] == "crow")
    }

    @Test("A work session in a workspace's worktree runs as that workspace's account; HOME is untouched")
    func claimedSessionRunsAsItsWorkspace() throws {
        let config = Self.accountConfig()
        let session = Session(name: "w", kind: .work, agentKind: .claudeCode)
        // The same path rule the terminal launch uses claims the session.
        let match = try #require(SessionService.gatewayMatch(
            worktreePath: "\(Self.devRoot)/Work/app-12-fix", prLinks: [], devRoot: Self.devRoot, config: config))
        #expect(match.workspaceName == "Work")
        let base = ["HOME": "/Users/op", "CLAUDE_CONFIG_DIR": "/Users/op/.claude-login"]
        let env = AgentRuntimeEnvironment.build(
            session: session, match: match, workspaces: config.workspaces, telemetryPort: nil, base: base,
            home: "/Users/op", readFile: Self.none)
        #expect(env["CLAUDE_CONFIG_DIR"] == "/Users/op/.claude-work")
        #expect(env["HOME"] == "/Users/op")
        #expect(env["ANTHROPIC_BASE_URL"] == "https://gw.example.test/v1")
        #expect(env["CROW_SESSION_ID"] == session.id.uuidString)

        // A workspace with no dir of its own leaves the login's.
        let plain = try #require(SessionService.gatewayMatch(
            worktreePath: "\(Self.devRoot)/Plain/app-13-fix", prLinks: [], devRoot: Self.devRoot, config: config))
        let plainEnv = AgentRuntimeEnvironment.build(
            session: session, match: plain, workspaces: config.workspaces, telemetryPort: nil, base: base,
            home: "/Users/op", readFile: Self.none)
        #expect(plainEnv["CLAUDE_CONFIG_DIR"] == "/Users/op/.claude-login")
    }

    @Test("A Manager tagged with that workspace runs as the default account, like its terminal")
    func taggedManagerIsDefault() {
        let config = Self.accountConfig()
        let work = config.workspaces[0]
        let manager = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode)
        let match = ManagerSessionController.managerGatewayMatch(workspaceTag: work.id, config: config)
        #expect(match.workspaceID == work.id)
        let env = AgentRuntimeEnvironment.build(
            session: manager, match: match, workspaces: config.workspaces, telemetryPort: nil,
            base: ["HOME": "/Users/op"], home: "/Users/op", readFile: Self.none)
        #expect(env["CLAUDE_CONFIG_DIR"] == nil)
        #expect(env["HOME"] == "/Users/op")
        // The tagged Manager's gateway still applies; only the account is the default.
        #expect(env["ANTHROPIC_BASE_URL"] == "https://gw.example.test/v1")

        let account = AgentRuntimeEnvironment.account(
            for: .manager, match: match, workspaces: config.workspaces, loginEnv: [:], home: "/Users/op")
        #expect(account.isDefault)
        let worker = AgentRuntimeEnvironment.account(
            for: .work, match: match, workspaces: config.workspaces, loginEnv: [:], home: "/Users/op")
        #expect(worker.configDir == "/Users/op/.claude-work")
    }

    // MARK: - A Codex runner (crow#1872)

    @Test("A Codex runner gets the Crow session variables and none of Claude's, whatever its workspace")
    func codexRunnerEnvironment() throws {
        let config = Self.accountConfig()
        let session = Session(name: "c", kind: .work, agentKind: .codex)
        let match = try #require(SessionService.gatewayMatch(
            worktreePath: "\(Self.devRoot)/Work/app-12-fix", prLinks: [], devRoot: Self.devRoot, config: config))
        var base = Self.parent.merging(Self.parentSession) { $1 }
        base["CMUX_SURFACE_ID"] = "surface-1"
        base["CODEX_HOME"] = "/Users/op/.codex-work"
        base[CodexGatewayArgs.keyEnvVar] = "sk-citadel-TESTTESTTEST"
        base[CodexGatewayArgs.crowSessionEnvVar] = "someone-else"
        let env = AgentRuntimeEnvironment.build(
            session: session, match: match, workspaces: config.workspaces, telemetryPort: 4318, base: base,
            home: "/Users/op", readFile: Self.none)
        #expect(env["CROW_SESSION_ID"] == session.id.uuidString)
        #expect(env["CROW_ARTIFACTS_DIR"] == ArtifactPaths.dir(sessionID: session.id).path)
        #expect(env["PATH"] == "/opt/homebrew/bin:/usr/bin")
        // crowd's own Codex home (crow#1872 review): the folder launch prep
        // writes to, resolved from the same base, is the one the runner reads.
        #expect(env["CODEX_HOME"] == "/Users/op/.codex-work")
        #expect(CodexHome.path(environment: env) == CodexHome.path(environment: base))
        // No OTEL, no entrypoint, no Claude account, no Anthropic gateway.
        for key in Self.otelKeys + ["CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_AUTO_MODE_SERVER"] {
            #expect(env[key] == nil, "\(key)")
        }
        for key in AgentRuntimeEnvironment.gatewayVariables { #expect(env[key] == nil, "\(key)") }
        for key in AgentRuntimeEnvironment.parentSessionVariables { #expect(env[key] == nil, "\(key)") }
        // A login shell's Codex gateway values never carry over: crowd sets them per session.
        for key in AgentRuntimeEnvironment.codexGatewayVariables { #expect(env[key] == nil, "\(key)") }
        #expect(env.keys.filter { $0.hasPrefix("CMUX_") }.isEmpty)
    }

    @Test("A routed Codex runner carries its key and Crow headers in env; unrouted, none of them")
    func codexGatewayVariables() {
        var env: [String: String] = ["PATH": "/usr/bin"]
        AgentRuntimeEnvironment.applyCodexGateway(
            &env, key: "sk-citadel-TESTTESTTEST", sessionID: Self.session, crowVersion: "9.9.9")
        #expect(env[CodexGatewayArgs.keyEnvVar] == "sk-citadel-TESTTESTTEST")
        #expect(env[CodexGatewayArgs.crowVersionEnvVar] == "9.9.9")
        #expect(env[CodexGatewayArgs.crowSessionEnvVar] == CrowSessionHeader.value(for: Self.session))
        #expect(Set(env.keys).subtracting(["PATH"]) == Set(AgentRuntimeEnvironment.codexGatewayVariables))
        // Every secret it sets is one the runner keeps out of Codex's shell commands.
        let secrets = env.filter { $0.value == "sk-citadel-TESTTESTTEST" }.map(\.key)
        #expect(Set(secrets).isSubset(of: Set(AgentRuntimeEnvironment.codexSecretVariables)))
        #expect(AgentRuntimeEnvironment.codexSecretVariables == [CodexGatewayArgs.keyEnvVar])

        // A key that could break a header goes in empty, as on the terminal.
        AgentRuntimeEnvironment.applyCodexGateway(&env, key: "bad\nkey", sessionID: Self.session, crowVersion: "9.9.9")
        #expect(env[CodexGatewayArgs.keyEnvVar] == "")

        AgentRuntimeEnvironment.applyCodexGateway(&env, key: nil, sessionID: Self.session)
        #expect(env == ["PATH": "/usr/bin"])
    }

    @Test("A Codex runner's start options: exclude_env always, gateway only when its gateway routes Codex")
    func codexStartOptions() throws {
        let routed = WorkspaceGateway(
            baseURL: "https://corveil.io", customHeaders: ["x-citadel-api-key": "sk-citadel-TESTTESTTEST"],
            codexUpstream: .openaiAPI)
        let options = AgentRuntimeEnvironment.codexStartOptions(gateway: routed)
        #expect(options["exclude_env"] == .array([.string("CROW_CORVEIL_GATEWAY_KEY")]))
        let gateway = try #require(options["gateway"]?.objectValue)
        #expect(gateway["base_url"] == .string("https://corveil.io/v1"))
        #expect(gateway["upstream"] == .string("openai_api"))
        let text = String(decoding: try JSONEncoder().encode(JSONValue.object(options)), as: UTF8.self)
        #expect(!text.contains("TESTTESTTEST"))

        // No gateway, one not opted in, or one that isn't Corveil: no route.
        let unrouted: [WorkspaceGateway?] = [
            nil,
            WorkspaceGateway(baseURL: "https://corveil.io", customHeaders: ["x-citadel-api-key": "k"]),
            WorkspaceGateway(baseURL: "https://gw.example.test", customHeaders: ["Authorization": "Bearer x"],
                             codexUpstream: .auto),
        ]
        for g in unrouted {
            #expect(AgentRuntimeEnvironment.codexStartOptions(gateway: g)
                == ["exclude_env": .array([.string("CROW_CORVEIL_GATEWAY_KEY")])])
        }
    }

    /// crow#1874: a Codex thread moves between runtimes only under the
    /// `model_provider` it was recorded under. For every gateway a workspace
    /// can have, the SDK runner (its start options' `gateway.provider`, else
    /// config.toml's) and the terminal launch (`CodexThreadProvider.launchProvider`
    /// over its route) pick the same one, and `set-runtime` checks threads
    /// against it (`CodexThreadProvider.threadProvider`).
    @Test("The SDK runner and the terminal run a Codex thread under the same model provider")
    func codexRuntimesAgreeOnTheProvider() {
        let key = ["x-citadel-api-key": "sk-citadel-TESTTESTTEST"]
        let gateways: [WorkspaceGateway?] = [
            nil,
            WorkspaceGateway(baseURL: "", customHeaders: [:]),
            WorkspaceGateway(baseURL: "https://corveil.io", customHeaders: key),
            WorkspaceGateway(baseURL: "https://gw.example.test", customHeaders: ["Authorization": "Bearer x"], codexUpstream: .auto),
            WorkspaceGateway(baseURL: "https://x/$(id)", customHeaders: key, codexUpstream: .auto),
            WorkspaceGateway(baseURL: "https://corveil.io", customHeaders: key, codexUpstream: .auto),
            WorkspaceGateway(baseURL: "https://corveil.io/v1/", customHeaders: key, codexUpstream: .chatgptCodex),
            WorkspaceGateway(baseURL: "https://corveil.io", customHeaders: key, codexUpstream: .openaiAPI),
        ]
        let configured = { "mock-provider" }
        var routed = 0
        for gateway in gateways {
            let sdk = AgentRuntimeEnvironment.codexStartOptions(gateway: gateway)["gateway"]?.objectValue?["provider"]
                .flatMap { if case .string(let p) = $0 { return p } else { return nil } } ?? configured()
            for auth in [CodexGatewayArgs.AuthMode?.none, .apiKey, .chatgpt] {
                let route = try? CodexGatewayArgs.route(for: gateway, authMode: { auth }).get()
                let terminal = CodexThreadProvider.launchProvider(route: route, configured: configured)
                #expect(sdk == terminal, "\(String(describing: gateway)) signed in as \(String(describing: auth))")
            }
            #expect(CodexThreadProvider.threadProvider(gateway: gateway, configured: configured) == sdk)
            if sdk == CodexGatewayArgs.providerID { routed += 1 }
        }
        #expect(routed == 3, "the three opted-in Corveil gateways route; the rest use config.toml's")
    }

    /// crow#1874: a Codex Manager switches runtimes too, and both of its
    /// runtimes read the Manager rule's gateway (`codexCandidateGateway`): an
    /// untagged Manager's `managerGateway`, a tagged one's workspace's, or
    /// none when that workspace has none or is gone (CROW-1478). So its
    /// terminal and its runner run its thread under one provider, and a
    /// tagged Manager in a workspace without a gateway runs under
    /// config.toml's on both, never under the Manager gateway's.
    @Test("A Codex Manager's terminal and runner run its thread under one provider, by the Manager rule")
    func codexManagerRuntimesAgreeOnTheProvider() {
        let key = ["x-citadel-api-key": "sk-citadel-TESTTESTTEST"]
        let routedGateway = WorkspaceGateway(baseURL: "https://corveil.io", customHeaders: key, codexUpstream: .auto)
        let routedWork = WorkspaceInfo(name: "Work", gateway: routedGateway)
        let bare = WorkspaceInfo(name: "Plain")
        var config = AppConfig()
        config.managerGateway = routedGateway
        config.workspaces = [routedWork, bare]
        var noManagerGateway = config
        noManagerGateway.managerGateway = nil
        let configured = { "mock-provider" }
        let cases: [(AppConfig, UUID?, String)] = [
            (config, nil, CodexGatewayArgs.providerID),
            (noManagerGateway, nil, "mock-provider"),
            (noManagerGateway, routedWork.id, CodexGatewayArgs.providerID),
            (config, bare.id, "mock-provider"),
            (config, UUID(), "mock-provider"),
        ]
        for (config, tag, expected) in cases {
            let gateway = ManagerSessionController.managerGatewayMatch(workspaceTag: tag, config: config).gateway
            let sdk = AgentRuntimeEnvironment.codexStartOptions(gateway: gateway)["gateway"]?.objectValue?["provider"]
                .flatMap { if case .string(let p) = $0 { return p } else { return nil } } ?? configured()
            let label = "tag \(String(describing: tag)), manager gateway \(config.managerGateway != nil)"
            #expect(sdk == expected, "\(label)")
            for auth in [CodexGatewayArgs.AuthMode?.none, .apiKey, .chatgpt] {
                let route = try? CodexGatewayArgs.route(for: gateway, authMode: { auth }).get()
                #expect(CodexThreadProvider.launchProvider(route: route, configured: configured) == expected, "\(label)")
            }
            #expect(CodexThreadProvider.threadProvider(gateway: gateway, configured: configured) == expected, "\(label)")
        }
    }

    @Test("The gateway start option names the provider and env variables, never the key")
    func codexGatewayOption() throws {
        let route = CodexGatewayArgs.RuntimeRoute(baseURL: "https://corveil.io/v1", upstream: .auto)
        let option = AgentRuntimeEnvironment.codexGatewayOption(route)
        let object = try #require(option.objectValue)
        #expect(object["provider"] == .string("crow-corveil"))
        #expect(object["base_url"] == .string("https://corveil.io/v1"))
        #expect(object["wire_api"] == .string("responses"))
        #expect(object["requires_openai_auth"] == .bool(true))
        // `auto` goes as configured: the runner resolves it with account/read.
        #expect(object["upstream"] == .string("auto"))
        #expect(object["env_http_headers"] == .object([
            "X-Corveil-Key": .string("CROW_CORVEIL_GATEWAY_KEY"),
            "X-Crow-Version": .string("CROW_GATEWAY_CROW_VERSION"),
            "X-Crow-Session": .string("CROW_GATEWAY_CROW_SESSION"),
        ]))
        let text = String(decoding: try JSONEncoder().encode(option), as: UTF8.self)
        #expect(!text.contains("sk-"))
    }
}

/// crow#2037: what an OpenCode session's runner gets from crowd.
@Suite("OpenCode runner environment and route (crow#2037)")
struct OpencodeRunnerEnvironmentTests {
    private static let key = "sk-citadel-TESTTESTTEST"
    private static func gateway(
        _ url: String = "https://corveil.io", headers: [String: String] = ["x-citadel-api-key": key]
    ) -> WorkspaceGateway { WorkspaceGateway(baseURL: url, customHeaders: headers) }

    @Test("The environment is a Codex runner's: Crow's session variables, and no gateway variable of Claude's or Crow's")
    func environment() {
        let id = UUID()
        let base = [
            "PATH": "/usr/bin", "HOME": "/Users/op", "ANTHROPIC_BASE_URL": "https://corveil.io",
            "ANTHROPIC_CUSTOM_HEADERS": "x-citadel-api-key: \(Self.key)", CodexGatewayArgs.keyEnvVar: Self.key,
        ]
        let env = AgentRuntimeEnvironment.relayProcessEnvironment(sessionID: id, base: base)
        #expect(env["CROW_SESSION_ID"] == id.uuidString && env["PATH"] == "/usr/bin")
        #expect(!env.values.contains { $0.contains(Self.key) })
        #expect(env["ANTHROPIC_BASE_URL"] == nil)
        // The runner names Crow's database itself.
        #expect(env["OPENCODE_DB"] == nil && env["XDG_DATA_HOME"] == nil)
    }

    @Test("A workspace's gateway routes OpenCode with no opt-in; one Crow can't use refuses, and never goes past it")
    func route() throws {
        #expect(AgentRuntimeEnvironment.relayRoute(for: nil, agent: "OpenCode") == .none)
        #expect(AgentRuntimeEnvironment.relayRoute(for: Self.gateway("", headers: [:]), agent: "OpenCode") == .none)
        #expect(AgentRuntimeEnvironment.relayRoute(for: Self.gateway(), agent: "OpenCode") == .gateway(baseURL: "https://corveil.io/v1"))
        for bad in [Self.gateway(headers: ["X-Other": "v"]), Self.gateway("ftp://corveil.io"), Self.gateway("not a url")] {
            guard case .refused(let why) = AgentRuntimeEnvironment.relayRoute(for: bad, agent: "OpenCode") else {
                Issue.record("\(bad.baseURL) isn't refused")
                continue
            }
            #expect(!why.contains(Self.key))
            #expect(AgentRuntimeEnvironment.opencodeStartOptions(gateway: bad)["gateway"] == nil)
        }

        let options = AgentRuntimeEnvironment.opencodeStartOptions(gateway: Self.gateway())
        #expect(options["exclude_env"] == .array([.string("CROW_CORVEIL_GATEWAY_KEY")]))
        #expect(options["gateway"]?.objectValue?["base_url"] == .string("https://corveil.io/v1"))
        let text = String(decoding: try JSONEncoder().encode(JSONValue.object(options)), as: UTF8.self)
        #expect(!text.contains("TESTTESTTEST"))
        #expect(AgentRuntimeEnvironment.opencodeStartOptions(gateway: nil).keys.sorted() == ["exclude_env"])
    }

    /// crow#2039: `review_isolation` for a review and nothing else, with a
    /// gateway or without one, or with one Crow can't use.
    @Test("A review's start options ask the runner to keep the clone's config out")
    func reviewIsolation() {
        for gateway in [nil, Self.gateway(), Self.gateway("not a url")] {
            #expect(AgentRuntimeEnvironment.opencodeStartOptions(gateway: gateway, review: true)["review_isolation"]
                == .bool(true))
            #expect(AgentRuntimeEnvironment.opencodeStartOptions(gateway: gateway, review: false)["review_isolation"] == nil)
        }
    }

    /// crow#2039: `auto` needs the operator's own choice, and then it is the
    /// mode an OpenCode job or Manager starts in, whatever the auto settings say.
    @Test("With the choice to run without asking, OpenCode has auto, says what it does, and starts in it")
    func withoutAsking() {
        #expect(AgentRuntimePermissionMode.modes(for: .openCode, withoutAsking: true) == AgentRuntimePermissionMode.all)
        #expect(AgentRuntimePermissionMode.effective("auto", for: .openCode, withoutAsking: true) == "auto")
        #expect(AgentComposerOptions.pickerModes(for: .openCode, withoutAsking: true).contains("auto"))
        #expect(AgentComposerOptions.description(forMode: "auto", agent: .openCode).contains("no sandbox"))
        #expect(!AgentComposerOptions.description(forMode: "auto", agent: .codex).contains("no sandbox"))

        func manager(_ auto: Bool, _ unasked: Bool) -> String {
            AgentRuntimePermissionMode.effective(
                AgentRuntimePermissionMode.initial(
                    for: .manager, coderViewAutoPermissionMode: true, managerAutoPermissionMode: auto,
                    withoutAsking: unasked),
                for: .openCode, withoutAsking: unasked)
        }
        func job(_ auto: Bool, _ unasked: Bool) -> String {
            AgentRuntimePermissionMode.effective(
                AgentRuntimePermissionMode.job(autoPermissionMode: auto, withoutAsking: unasked),
                for: .openCode, withoutAsking: unasked)
        }
        for auto in [false, true] {
            #expect(manager(auto, false) == "default" && manager(auto, true) == "auto")
            #expect(job(auto, false) == "default" && job(auto, true) == "auto")
        }

        let modes = AgentRuntimePermissionMode.modes(for: .openCode)
        let why = AgentRuntimePermissionMode.unknownMode(modes, asked: "auto", agent: .openCode)
        #expect(why.contains("no sandbox") && why.contains("--opencode-managers-without-asking true"))
        #expect(!AgentRuntimePermissionMode.unknownMode(modes, asked: "yolo", agent: .openCode).contains("sandbox"))
        #expect(!AgentRuntimePermissionMode.unknownMode(modes, asked: "auto", agent: .codex).contains("sandbox"))
    }

    @Test("Permission modes: every picker mode but auto, which runs as default; an effort is any variant's name")
    func modesAndEfforts() {
        let modes = AgentRuntimePermissionMode.modes(for: .openCode)
        #expect(!modes.contains("auto"))
        #expect(Set(modes) == Set(AgentRuntimePermissionMode.all).subtracting(["auto"]))
        #expect(AgentRuntimePermissionMode.effective("auto", for: .openCode) == "default")
        #expect(AgentRuntimePermissionMode.effective("plan", for: .openCode) == "plan")
        #expect(AgentRuntimePermissionMode.effective("auto", for: .codex) == "auto")
        #expect(!AgentComposerOptions.pickerModes(for: .openCode).contains("auto"))

        for ok in ["high", "xhigh", "max", "thinking-32k", "v1.5_b"] {
            #expect(AgentComposerOptions.effortProblem(ok, agent: .openCode) == nil, "\(ok)")
        }
        for bad in ["", "two words", "-x", "a\nb", String(repeating: "a", count: 65)] {
            #expect(AgentComposerOptions.effortProblem(bad, agent: .openCode) != nil, "\(bad)")
        }
        #expect(AgentComposerOptions.effortProblem("minimal", agent: .claudeCode) != nil)
    }

    @Test("An OpenCode parent whose settings ask for auto passes on default, as it runs")
    func parentMode() {
        var config = AppConfig()
        config.coderViewAutoPermissionMode = true
        #expect(ChildSpawn.parentPermissionMode(Session(name: "p", agentKind: .openCode, agentRuntime: .sdk), config: config)
            == "default")
        #expect(ChildSpawn.parentPermissionMode(Session(name: "p", agentKind: .codex, agentRuntime: .sdk), config: config)
            == "auto")
        // crow#2039: a Manager's only once the operator lets it run unasked.
        let manager = Session(name: "m", kind: .manager, agentKind: .openCode, agentRuntime: .sdk)
        #expect(config.managerAutoPermissionMode)
        #expect(ChildSpawn.parentPermissionMode(manager, config: config) == "default")
        config.sdkRuntime.openCodeManagersWithoutAsking = true
        #expect(ChildSpawn.parentPermissionMode(manager, config: config) == "auto")
    }

    @Test("New's row for OpenCode: on the SDK where it starts, and Auto for a Manager only by the operator's choice")
    func startOptionsRow() {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let host = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "opencode"]),
            node: ok, claude: ok, opencode: ok)
        var config = AppConfig()
        config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk, "manager": .sdk, "review": .sdk])
        #expect(StartOptions.agents.contains(.openCode))
        func row(_ host: AgentRuntimeStatus?) -> [String: JSONValue] {
            StartOptions.row(.openCode, name: "OpenCode", available: true, config: config, host: host, catalog: nil)
                .objectValue ?? [:]
        }
        let ready = row(host)
        #expect(ready["work_runtime"] == .string("sdk") && ready["sdk_problem"] == .null)
        #expect(ready["manager_runtime"] == .string("sdk") && ready["review_runtime"] == .string("sdk"))
        #expect(ready["models"] == .array([]) && ready["effort_levels"] == .array([]))
        func modes(_ row: [String: JSONValue], _ key: String) -> [String] {
            (row[key]?.arrayValue ?? []).compactMap { $0.objectValue?["value"]?.stringValue }
        }
        for key in ["permission_modes", "manager_permission_modes"] {
            let listed = modes(ready, key)
            #expect(listed.contains("plan") && listed.contains("default") && !listed.contains("auto"), "\(key)")
        }
        #expect(config.managerAutoPermissionMode && ready["manager_permission_mode"] == .string("default"))
        config.sdkRuntime.openCodeManagersWithoutAsking = true
        let unasked = row(host)
        #expect(modes(unasked, "manager_permission_modes").contains("auto"))
        #expect(!modes(unasked, "permission_modes").contains("auto"), "a work session and a review never")
        #expect(unasked["manager_permission_mode"] == .string("auto"))
        config.sdkRuntime.openCodeManagersWithoutAsking = false
        for key in ["work_runtime", "manager_runtime", "review_runtime"] {
            #expect(row(nil)[key] == .string("terminal"), "\(key)")
        }
        #expect(row(nil)["sdk_problem"]?.stringValue?.contains("can't start opencode here") == true)
    }
}

/// crow#2037: an SDK OpenCode session's worktree loses Crow's terminal
/// plugin, so its state is reported once, and gets nothing of Claude Code's.
@Suite("OpenCode runner launch preparation (crow#2037)")
@MainActor
struct OpencodeRuntimeLaunchTests {
    @Test("Crow's plugin a terminal launch left is removed, the user's stays, and no key or Claude hook is written")
    func preparation() throws {
        AgentRegistry.shared.register(OpenCodeAgent())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("crow-2037-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = Session(name: "o", kind: .work, agentKind: .openCode, agentRuntime: .sdk)
        try OpenCodeHookConfigWriter().writeHookConfig(
            worktreePath: folder.path, sessionID: session.id, crowPath: "/opt/crow/bin/crow")
        let plugins = folder.appendingPathComponent(".opencode/plugins")
        let ours = plugins.appendingPathComponent("crow-hooks.js").path
        #expect(FileManager.default.fileExists(atPath: ours))
        // OpenCode doesn't read Claude Code's settings, so what a Claude
        // launch and the user left there stays as it is.
        let settings = folder.appendingPathComponent(".claude/settings.local.json")
        let left = #"{"env": {"ANTHROPIC_BASE_URL": "https://gw.example"}, "permissions": {"allow": ["Bash(ls)"]}}"#
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try left.write(to: settings, atomically: true, encoding: .utf8)
        let theirs = plugins.appendingPathComponent("mine.js")
        try "export default {}".write(to: theirs, atomically: true, encoding: .utf8)

        let appState = AppState()
        appState.sessions = [session]
        appState.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "repo", repoPath: folder.path, worktreePath: folder.path,
            branch: "feature/x")]
        let service = SessionService(
            store: JSONStore(directory: folder.appendingPathComponent("store", isDirectory: true)), appState: appState)
        var codexPrepared = 0
        service.codexRuntimeLaunchPreparer = { _, _ in codexPrepared += 1 }

        // Twice, as a restart prepares it again.
        for _ in 0..<2 {
            #expect(service.prepareAgentRuntimeLaunch(sessionID: session.id) == folder.path)
            #expect(!FileManager.default.fileExists(atPath: ours))
            #expect(FileManager.default.fileExists(atPath: theirs.path))
        }
        #expect(codexPrepared == 0)
        #expect(try String(contentsOf: settings, encoding: .utf8) == left)
    }
}

/// crow#2042: what a Grok Build session's runner gets from crowd.
@Suite("Grok Build runner environment, route and options (crow#2042)")
struct GrokRunnerEnvironmentTests {
    private static let key = "sk-citadel-TESTTESTTEST"
    private static func gateway(
        _ url: String = "https://corveil.io", headers: [String: String] = ["x-citadel-api-key": key]
    ) -> WorkspaceGateway { WorkspaceGateway(baseURL: url, customHeaders: headers) }

    @Test("Its environment is OpenCode's: Crow's session variables, no gateway variable, and the user's own Grok home")
    func environment() {
        let session = Session(name: "g", kind: .work, agentKind: .grok, agentRuntime: .sdk)
        let base = [
            "PATH": "/usr/bin", "GROK_HOME": "/Users/op/grok", "ANTHROPIC_BASE_URL": "https://corveil.io",
            "ANTHROPIC_CUSTOM_HEADERS": "x-citadel-api-key: \(Self.key)", CodexGatewayArgs.keyEnvVar: Self.key,
        ]
        let env = AgentRuntimeEnvironment.build(
            session: session, match: nil, workspaces: [], telemetryPort: 4318, base: base, home: "/Users/op",
            readFile: { _ in nil })
        #expect(env["CROW_SESSION_ID"] == session.id.uuidString && env["GROK_HOME"] == "/Users/op/grok")
        #expect(!env.values.contains { $0.contains(Self.key) })
        #expect(env["ANTHROPIC_BASE_URL"] == nil && env["CLAUDE_CODE_ENTRYPOINT"] == nil)
        #expect(!env.keys.contains { $0.hasPrefix("OTEL_") })
    }

    @Test("A workspace's gateway routes Grok, or the start is refused with a reason; it never goes past the gateway")
    func route() throws {
        func refusal(_ gateway: WorkspaceGateway?, key: String?) -> String? {
            var env: [String: String] = [:]
            AgentRuntimeEnvironment.applyCodexGateway(&env, key: key, sessionID: UUID())
            return AgentRuntimeEnvironment.relayRefusal(for: gateway, agent: "Grok Build", environment: env)
        }
        #expect(refusal(nil, key: nil) == nil)
        #expect(refusal(Self.gateway(), key: Self.key) == nil)
        // The key couldn't be read, or holds a character no header takes.
        for key in [nil, "", "a\nb"] as [String?] {
            #expect(refusal(Self.gateway(), key: key)?.contains("doesn't send Grok Build past the gateway") == true)
        }
        for bad in [Self.gateway(headers: ["X-Other": "v"]), Self.gateway("ftp://corveil.io"), Self.gateway("not a url")] {
            let why = try #require(refusal(bad, key: Self.key))
            #expect(why.contains("Grok Build") && !why.contains("OpenCode") && !why.contains(Self.key), "\(why)")
            #expect(AgentRuntimeEnvironment.grokStartOptions(gateway: bad)["gateway"] == nil)
        }

        let options = AgentRuntimeEnvironment.grokStartOptions(gateway: Self.gateway())
        #expect(options.keys.sorted() == ["exclude_env", "gateway"])
        #expect(options["exclude_env"] == .array([.string("CROW_CORVEIL_GATEWAY_KEY")]))
        #expect(options["gateway"]?.objectValue?["base_url"] == .string("https://corveil.io/v1"))
        let text = String(decoding: try JSONEncoder().encode(JSONValue.object(options)), as: UTF8.self)
        #expect(!text.contains("TESTTESTTEST"))
        #expect(AgentRuntimeEnvironment.grokStartOptions(gateway: nil).keys.sorted() == ["exclude_env"])
    }

    @Test("Permission modes: default and plan, and any other runs as default; an effort is what the model lists")
    func modesAndEfforts() {
        #expect(AgentRuntimePermissionMode.modes(for: .grok) == ["default", "plan"])
        for mode in ["auto", "acceptEdits", "dontAsk"] {
            #expect(AgentRuntimePermissionMode.effective(mode, for: .grok) == "default", "\(mode)")
        }
        #expect(AgentRuntimePermissionMode.effective("plan", for: .grok) == "plan")
        #expect(AgentComposerOptions.pickerModes(for: .grok) == ["default"])
        #expect(AgentStartChoice.startModes(for: .grok) == ["plan", "default"])
        #expect(AgentComposerOptions.description(forMode: "default", agent: .grok).contains("without asking"))
        #expect(AgentComposerOptions.effortLevels(for: .grok).isEmpty)
        #expect(AgentComposerOptions.effortProblem("xhigh", agent: .grok) == nil)
        for bad in ["", "two words", "-x", "a\nb"] {
            #expect(AgentComposerOptions.effortProblem(bad, agent: .grok)?.contains("Grok Build") == true, "\(bad)")
        }
        #expect(throws: AgentStartChoice.Invalid.self) {
            try AgentStartChoice(permissionMode: "auto").check(agent: .grok, runtime: .sdk)
        }
        #expect(agentOptionsUncheckedWarning(agent: .grok).contains("Grok Build isn't running"))
    }

    @Test("A Grok parent asked for auto passes on default on the SDK runtime, and auto from a terminal, which has it")
    func parentMode() {
        var config = AppConfig()
        config.coderViewAutoPermissionMode = true
        func mode(_ runtime: AgentRuntime) -> String {
            ChildSpawn.parentPermissionMode(Session(name: "p", agentKind: .grok, agentRuntime: runtime), config: config)
        }
        #expect(mode(.sdk) == "default" && mode(.terminal) == "auto")
    }

    @Test("New's row for Grok Build: a work session on the SDK where it starts, every other kind in a terminal")
    func startOptionsRow() {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let host = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "grok"]),
            node: ok, claude: ok, grok: ok)
        var config = AppConfig()
        config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk, "manager": .sdk, "review": .sdk])
        #expect(StartOptions.agents.contains(.grok))
        func row(_ host: AgentRuntimeStatus?) -> [String: JSONValue] {
            StartOptions.row(.grok, name: "Grok Build", available: true, config: config, host: host, catalog: nil)
                .objectValue ?? [:]
        }
        let ready = row(host)
        #expect(ready["work_runtime"] == .string("sdk") && ready["sdk_problem"] == .null)
        #expect(ready["manager_runtime"] == .string("terminal") && ready["review_runtime"] == .string("terminal"))
        let modes = (ready["permission_modes"]?.arrayValue ?? []).compactMap { $0.objectValue?["value"]?.stringValue }
        #expect(modes == ["plan", "default"])
        #expect(row(nil)["work_runtime"] == .string("terminal"))
        #expect(row(nil)["sdk_problem"]?.stringValue?.contains("can't start grok here") == true)
    }
}

/// crow#2042: an SDK Grok Build session's worktree loses Crow's terminal
/// hooks, so its state is reported once, and the gateway block a Claude launch
/// left, which Grok would read.
@Suite("Grok Build runner launch preparation (crow#2042)")
@MainActor
struct GrokRuntimeLaunchTests {
    @Test("Crow's hooks and a left-over gateway key are removed; the user's hooks and settings stay")
    func preparation() throws {
        AgentRegistry.shared.register(GrokAgent())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("crow-grok-launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = Session(name: "g", kind: .work, agentKind: .grok, agentRuntime: .sdk)
        try GrokHookConfigWriter().writeHookConfig(
            worktreePath: folder.path, sessionID: session.id, crowPath: "/opt/crow/bin/crow")
        let hooks = folder.appendingPathComponent(".grok/hooks")
        let ours = hooks.appendingPathComponent("crow.json").path
        #expect(FileManager.default.fileExists(atPath: ours))
        let theirs = hooks.appendingPathComponent("mine.json")
        try "{}".write(to: theirs, atomically: true, encoding: .utf8)
        let settings = folder.appendingPathComponent(".claude/settings.local.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"env": {"ANTHROPIC_BASE_URL": "https://gw.example", "ANTHROPIC_CUSTOM_HEADERS": "x-citadel-api-key: sk-citadel-TESTTESTTEST", "MINE": "1"}, "permissions": {"allow": ["Bash(ls)"]}}"#
            .write(to: settings, atomically: true, encoding: .utf8)

        let appState = AppState()
        appState.sessions = [session]
        appState.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "repo", repoPath: folder.path, worktreePath: folder.path,
            branch: "feature/x")]
        let service = SessionService(
            store: JSONStore(directory: folder.appendingPathComponent("store", isDirectory: true)), appState: appState)
        var gated: [String] = []
        service.grokRuntimeLaunchGate = { gated.append($1) }

        // Twice, as a restart prepares it again.
        for _ in 0..<2 {
            #expect(service.prepareAgentRuntimeLaunch(sessionID: session.id) == folder.path)
            #expect(!FileManager.default.fileExists(atPath: ours))
            #expect(FileManager.default.fileExists(atPath: theirs.path))
            let left = try String(contentsOf: settings, encoding: .utf8)
            #expect(!left.contains("sk-citadel") && !left.contains("ANTHROPIC_"), "\(left)")
            #expect(left.contains("MINE") && left.contains("Bash(ls)"))
        }
        #expect(gated == [folder.path, folder.path])

        // Its runner takes no plugin of Crow's, whether or not one is installed.
        let options = service.agentRuntimeStartOptions(sessionID: session.id)
        #expect(options["skills_plugin"] == nil && options["exclude_env"] != nil)
    }
}

/// crow#2044: what an Antigravity session's runner gets from crowd.
@Suite("Antigravity runner environment, gateway refusal and options (crow#2044)")
struct AntigravityRunnerEnvironmentTests {
    private static let key = "sk-citadel-TESTTESTTEST"

    @Test("Its environment has Crow's session variables, the user's own HOME, and no gateway variable or telemetry")
    func environment() {
        let session = Session(name: "a", kind: .work, agentKind: .antigravity, agentRuntime: .sdk)
        let base = [
            "PATH": "/usr/bin", "HOME": "/Users/op", "ANTHROPIC_BASE_URL": "https://corveil.io",
            "ANTHROPIC_CUSTOM_HEADERS": "x-citadel-api-key: \(Self.key)", CodexGatewayArgs.keyEnvVar: Self.key,
        ]
        let env = AgentRuntimeEnvironment.build(
            session: session, match: nil, workspaces: [], telemetryPort: 4318, base: base, home: "/Users/op",
            readFile: { _ in nil })
        #expect(env["CROW_SESSION_ID"] == session.id.uuidString && env["HOME"] == "/Users/op")
        #expect(!env.values.contains { $0.contains(Self.key) })
        #expect(env["ANTHROPIC_BASE_URL"] == nil && env["CLAUDE_CODE_ENTRYPOINT"] == nil)
        #expect(!env.keys.contains { $0.hasPrefix("OTEL_") })
        #expect(AgentRuntimeEnvironment.antigravityStartOptions() == [
            "exclude_env": .array([.string("CROW_CORVEIL_GATEWAY_KEY")]),
        ])
    }

    @Test("Any gateway refuses Antigravity, with a reason that holds no key; it never refuses another agent")
    func gatewayRefusal() throws {
        func refusal(_ gateway: WorkspaceGateway?, _ agent: AgentKind = .antigravity) -> String? {
            AgentRuntimeEnvironment.noRouteRefusal(for: gateway, agent: agent)
        }
        #expect(refusal(nil) == nil)
        #expect(refusal(WorkspaceGateway(baseURL: "", customHeaders: [:])) == nil)
        for gateway in [
            WorkspaceGateway(baseURL: "https://corveil.io", customHeaders: ["x-citadel-api-key": Self.key]),
            WorkspaceGateway(baseURL: "https://corveil.io", customHeaders: [:]),
            WorkspaceGateway(baseURL: "not a url", customHeaders: ["X-Other": Self.key]),
        ] {
            let why = try #require(refusal(gateway))
            #expect(why.contains("Antigravity") && why.contains("gateway") && !why.contains(Self.key), "\(why)")
            for agent in [AgentKind.claudeCode, .codex, .openCode, .grok] {
                #expect(refusal(gateway, agent) == nil, "\(agent)")
            }
        }
    }

    @Test("Permission modes: Supervised, Auto-accept edits and Plan; any other runs as default")
    func modesAndEfforts() {
        #expect(AgentRuntimePermissionMode.modes(for: .antigravity) == ["default", "acceptEdits", "plan"])
        // Without asking is OpenCode's choice: it doesn't give Antigravity Auto.
        #expect(!AgentRuntimePermissionMode.modes(for: .antigravity, withoutAsking: true).contains("auto"))
        for mode in ["auto", "dontAsk"] {
            #expect(AgentRuntimePermissionMode.effective(mode, for: .antigravity) == "default", "\(mode)")
        }
        for mode in ["default", "acceptEdits", "plan"] {
            #expect(AgentRuntimePermissionMode.effective(mode, for: .antigravity) == mode)
        }
        #expect(!AgentComposerOptions.pickerModes(for: .antigravity).contains("auto"))
        #expect(Set(AgentStartChoice.startModes(for: .antigravity)) == ["plan", "default", "acceptEdits"])
        #expect(AgentComposerOptions.description(forMode: "plan", agent: .antigravity).contains("Asks before any change"))
        #expect(AgentComposerOptions.description(forMode: "plan", agent: .claudeCode).contains("changes nothing"))
        #expect(AgentComposerOptions.effortLevels(for: .antigravity).isEmpty)
        #expect(AgentComposerOptions.effortProblem("high", agent: .antigravity) == nil)
        for bad in ["", "two words", "-x", "a\nb"] {
            #expect(AgentComposerOptions.effortProblem(bad, agent: .antigravity)?.contains("Antigravity") == true, "\(bad)")
        }
        #expect(throws: AgentStartChoice.Invalid.self) {
            try AgentStartChoice(permissionMode: "auto").check(agent: .antigravity, runtime: .sdk)
        }
        #expect(agentOptionsUncheckedWarning(agent: .antigravity).contains("Antigravity isn't running"))
    }

    @Test("An Antigravity parent asked for auto passes on default on the SDK runtime, and auto from a terminal, which has it")
    func parentMode() {
        var config = AppConfig()
        config.coderViewAutoPermissionMode = true
        func mode(_ runtime: AgentRuntime) -> String {
            ChildSpawn.parentPermissionMode(
                Session(name: "p", agentKind: .antigravity, agentRuntime: runtime), config: config)
        }
        #expect(mode(.sdk) == "default" && mode(.terminal) == "auto")
    }

    @Test("New's row for Antigravity: a work session on the SDK where it starts, every other kind in a terminal")
    func startOptionsRow() {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        let host = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "antigravity"]),
            node: ok, claude: ok, antigravity: ok)
        var config = AppConfig()
        config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk, "manager": .sdk, "review": .sdk])
        #expect(StartOptions.agents.contains(.antigravity))
        func row(_ host: AgentRuntimeStatus?) -> [String: JSONValue] {
            StartOptions.row(.antigravity, name: "Antigravity", available: true, config: config, host: host, catalog: nil)
                .objectValue ?? [:]
        }
        let ready = row(host)
        #expect(ready["work_runtime"] == .string("sdk") && ready["sdk_problem"] == .null)
        #expect(ready["manager_runtime"] == .string("terminal") && ready["review_runtime"] == .string("terminal"))
        let modes = (ready["permission_modes"]?.arrayValue ?? []).compactMap { $0.objectValue?["value"]?.stringValue }
        #expect(Set(modes) == ["plan", "default", "acceptEdits"])
        #expect(row(nil)["work_runtime"] == .string("terminal"))
        #expect(row(nil)["sdk_problem"]?.stringValue?.contains("can't start antigravity here") == true)
    }
}

/// crow#2044: an SDK Antigravity session's worktree loses Crow's terminal
/// hooks, so its state is reported once. The live gate writes
/// `~/.gemini/config/mcp_config.json`, so it is replaced (ADR 0012).
@Suite("Antigravity runner launch preparation (crow#2044)")
@MainActor
struct AntigravityRuntimeLaunchTests {
    @Test("Crow's hook group is removed and the user's hooks stay, also in a file that doesn't parse")
    func preparation() throws {
        AgentRegistry.shared.register(AntigravityAgent())
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-antigravity-launch-\(UUID().uuidString)")
        let hooks = folder.appendingPathComponent(".agents/hooks.json")
        try FileManager.default.createDirectory(
            at: hooks.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try #"{"mine": {"Stop": [{"type": "command", "command": "say done"}]}}"#
            .write(to: hooks, atomically: true, encoding: .utf8)
        let session = Session(name: "a", kind: .work, agentKind: .antigravity, agentRuntime: .sdk)
        try AntigravityHookConfigWriter().writeHookConfig(
            worktreePath: folder.path, sessionID: session.id, crowPath: "/opt/crow/bin/crow")
        #expect(try String(contentsOf: hooks, encoding: .utf8).contains("hook-event"))

        let appState = AppState()
        appState.sessions = [session]
        appState.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "repo", repoPath: folder.path, worktreePath: folder.path,
            branch: "feature/x")]
        let service = SessionService(
            store: JSONStore(directory: folder.appendingPathComponent("store", isDirectory: true)), appState: appState)
        var gated: [String] = []
        service.antigravityRuntimeLaunchGate = { gated.append($1) }

        // Twice, as a restart prepares it again.
        for _ in 0..<2 {
            #expect(service.prepareAgentRuntimeLaunch(sessionID: session.id) == folder.path)
            let left = try String(contentsOf: hooks, encoding: .utf8)
            #expect(left.contains("say done") && !left.contains("hook-event"), "\(left)")
        }
        try "{ torn".write(to: hooks, atomically: true, encoding: .utf8)
        #expect(service.prepareAgentRuntimeLaunch(sessionID: session.id) == folder.path)
        #expect(try String(contentsOf: hooks, encoding: .utf8) == "{ torn")
        #expect(gated == [folder.path, folder.path, folder.path])

        // Its runner takes no plugin of Crow's, whether or not one is installed.
        #expect(service.agentRuntimeStartOptions(sessionID: session.id) == AgentRuntimeEnvironment.antigravityStartOptions())
    }
}

/// crow#1872: an SDK Codex session's launch preparation runs Codex's, never
/// Claude Code's. The live preparer writes `$CODEX_HOME`, so it is replaced.
@Suite("Codex runner launch preparation (crow#1872)")
@MainActor
struct CodexRuntimeLaunchTests {
    @Test("A Codex work session is prepared by Codex's preparer in its worktree, and nothing of Claude's is written")
    func codexPreparer() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("crow-1872-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = Session(name: "c", kind: .work, agentKind: .codex, agentRuntime: .sdk)
        let appState = AppState()
        appState.sessions = [session]
        appState.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "repo", repoPath: folder.path, worktreePath: folder.path,
            branch: "feature/x")]
        let store = JSONStore(directory: folder.appendingPathComponent("store", isDirectory: true))
        let service = SessionService(store: store, appState: appState)
        var prepared: [(UUID, String)] = []
        service.codexRuntimeLaunchPreparer = { prepared.append(($0.id, $1)) }

        #expect(service.prepareAgentRuntimeLaunch(sessionID: session.id) == folder.path)
        #expect(prepared.map(\.0) == [session.id])
        #expect(prepared.map(\.1) == [folder.path])
        // Claude's launch writes .claude/settings.local.json; Codex's doesn't here.
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(".claude").path))
    }
}
