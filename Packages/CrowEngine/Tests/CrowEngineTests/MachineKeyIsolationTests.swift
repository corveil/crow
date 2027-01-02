import CrowClaude
import CrowCodex
import CrowCore
import Foundation
import Testing

@testable import CrowEngine

/// ADR 0057: a workspace's Corveil machine key can start sessions on its
/// owner's machines, so no agent may hold it. Each test builds what one kind
/// of launch gives an agent, for a gateway with a machine key and the same
/// gateway without one, and expects the same bytes. So a later change that
/// passes any part of the field on fails here, in whatever form.
@Suite("Machine key: never reaches an agent (ADR 0057)")
struct MachineKeyIsolationTests {
    static let machineKey = "crv_machine_" + String(repeating: "0f", count: 24)
    static let session = UUID(uuidString: "6FC520BF-2E48-4EA8-9346-1A211D6C9221")!
    /// Stored as the key, and as a reference (`op` would print the key).
    static let stored = [machineKey, "op://Vault/Machine/key"]

    static func gateway(_ machineKey: String?) -> WorkspaceGateway {
        WorkspaceGateway(
            baseURL: "https://gw.example.test", customHeaders: ["x-citadel-api-key": "op://Vault/Gateway/key"],
            codexUpstream: .chatgptCodex, machineKey: machineKey)
    }

    /// Resolves the gateway key, and records a machine key read.
    static func op(_ reference: String) -> String? {
        #expect(!reference.contains("Machine"), "an agent's launch read the machine key")
        return reference.contains("Machine") ? machineKey : "sk-citadel-TESTTESTTEST"
    }

    static func holdsIt(_ text: String) -> Bool { text.contains("crv_machine") || text.contains("Vault/Machine") }

    @Test(arguments: stored)
    func aClaudeTerminalsHeadersAndLaunchLineAreUnchanged(_ key: String) throws {
        let with = try #require(GatewayResolver.resolve(
            Self.gateway(key), crowVersion: "1.2.3", crowSession: Self.session, resolveSecret: Self.op))
        let without = GatewayResolver.resolve(
            Self.gateway(nil), crowVersion: "1.2.3", crowSession: Self.session, resolveSecret: Self.op)
        #expect(with.customHeaders == without?.customHeaders && with.baseURL == without?.baseURL)
        #expect(!Self.holdsIt(with.customHeaders))
        #expect(with.customHeaders.contains("sk-citadel-TESTTESTTEST"))
        #expect(!Self.holdsIt(ClaudeLaunchArgs.gatewayEnvPrefix(with)))
    }

    @Test(arguments: stored)
    func aClaudeWorktreesSettingsFileHoldsNone(_ key: String) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("machine-key-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        ClaudeHookConfigWriter.writeGatewayEnv(
            dirPath: dir.path, resolved: GatewayResolver.resolve(Self.gateway(key), resolveSecret: Self.op),
            toolEnvScriptPath: dir.appendingPathComponent("tool-env.sh").path)
        let text = try String(contentsOf: dir.appendingPathComponent(".claude/settings.local.json"), encoding: .utf8)
        #expect(text.contains("ANTHROPIC_BASE_URL"))
        #expect(!Self.holdsIt(text))
    }

    @Test(arguments: stored, [AgentKind.claudeCode, .codex, .openCode, .grok, .antigravity])
    func anSDKSessionsEnvironmentAndStartOptionsAreUnchanged(_ key: String, _ agent: AgentKind) {
        func env(_ gateway: WorkspaceGateway) -> [String: String] {
            let workspace = WorkspaceInfo(name: "Acme", gateway: gateway)
            return AgentRuntimeEnvironment.build(
                session: Session(id: Self.session, name: "w", kind: .work, agentKind: agent),
                match: SessionService.GatewayMatch(taggedManagerWorkspace: workspace),
                workspaces: [workspace], telemetryPort: nil, base: ["PATH": "/usr/bin"], home: "/Users/op",
                readFile: { _ in nil })
        }
        let with = env(Self.gateway(key))
        #expect(with == env(Self.gateway(nil)))
        #expect(!with.contains { Self.holdsIt($0.key) || Self.holdsIt($0.value) })

        for options in [
            (AgentRuntimeEnvironment.codexStartOptions(gateway: Self.gateway(key)),
             AgentRuntimeEnvironment.codexStartOptions(gateway: Self.gateway(nil))),
            (AgentRuntimeEnvironment.opencodeStartOptions(gateway: Self.gateway(key)),
             AgentRuntimeEnvironment.opencodeStartOptions(gateway: Self.gateway(nil))),
            (AgentRuntimeEnvironment.grokStartOptions(gateway: Self.gateway(key)),
             AgentRuntimeEnvironment.grokStartOptions(gateway: Self.gateway(nil))),
        ] {
            #expect(options.0 == options.1)
            #expect(!Self.holdsIt("\(options.0)"))
        }
    }

    @Test(arguments: stored)
    func codexGetsTheGatewayKeyOnly(_ key: String) {
        #expect(CodexGatewayArgs.resolveKey(Self.gateway(key), resolveSecret: Self.op) == "sk-citadel-TESTTESTTEST")
        #expect(CodexGatewayArgs.runtimeRoute(for: Self.gateway(key)) == CodexGatewayArgs.runtimeRoute(for: Self.gateway(nil)))
    }
}
