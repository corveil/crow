import CrowClaude
import CrowCore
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
        let env = AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: Self.parent, telemetryPort: nil, gateway: nil)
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
        let on = AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: [:], telemetryPort: 4318, gateway: nil)
        #expect(on["CLAUDE_CODE_ENABLE_TELEMETRY"] == "1")
        #expect(on["OTEL_METRICS_EXPORTER"] == "otlp")
        #expect(on["OTEL_LOGS_EXPORTER"] == "otlp")
        #expect(on["OTEL_EXPORTER_OTLP_PROTOCOL"] == "http/json")
        #expect(on["OTEL_EXPORTER_OTLP_ENDPOINT"] == "http://localhost:4318")
        #expect(on["OTEL_RESOURCE_ATTRIBUTES"] == "crow.session.id=\(Self.session.uuidString)")

        let off = AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: [:], telemetryPort: nil, gateway: nil)
        for key in Self.otelKeys { #expect(off[key] == nil, "\(key)") }
    }

    @Test("The OTEL list is the one the terminal launch line exports")
    func telemetryMatchesTheTerminal() {
        let env = AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: [:], telemetryPort: 4318, gateway: nil)
        let prefix = ClaudeLaunchArgs.telemetryEnv(port: 4318, sessionID: Self.session)
            .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        for key in Self.otelKeys {
            #expect(prefix.contains("\(key)=\(env[key] ?? "<missing>")"), "\(key)")
        }
    }

    @Test("Gateway resolved: base URL and server-side auto mode set; headers removed")
    func gatewayResolved() {
        let env = AgentRuntimeEnvironment.build(
            sessionID: Self.session, base: Self.parent, telemetryPort: nil, gateway: Self.gateway)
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
            let env = AgentRuntimeEnvironment.build(
                sessionID: Self.session, base: Self.parent, telemetryPort: nil, gateway: gateway)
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
            let env = AgentRuntimeEnvironment.build(
                sessionID: Self.session, base: [:], telemetryPort: nil, gateway: gateway)
            #expect(env["ANTHROPIC_BASE_URL"] == resolved?.baseURL)
        }
    }

    @Test("With no SessionService, the session builder treats the gateway as unresolved")
    @MainActor
    func sessionBuilderWithoutService() {
        let session = Session(name: "w", kind: .work, agentKind: .claudeCode)
        let env = AgentRuntimeEnvironment.build(
            session: session, sessionService: nil, telemetryPort: 9, base: Self.parent)
        #expect(env["CROW_SESSION_ID"] == session.id.uuidString)
        #expect(env["OTEL_EXPORTER_OTLP_ENDPOINT"] == "http://localhost:9")
        #expect(env["ANTHROPIC_BASE_URL"] == nil && env["ANTHROPIC_CUSTOM_HEADERS"] == nil)
    }
}
