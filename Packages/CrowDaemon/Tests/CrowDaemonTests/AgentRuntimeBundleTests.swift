import CrowCore
import CrowIPC
import CrowEngine
import Foundation
import Testing

@testable import CrowDaemon

/// The Agent SDK runtime bundle crowd ships (crow#1615). Fixtures and fakes
/// only: no node, no network (ADR 0012).
@Suite("AgentRuntimeBundle")
struct AgentRuntimeBundleTests {

    static let versionsJSON = #"""
    {
      "protocol": 1,
      "sdk_version": "0.3.332",
      "claude_code_version": "2.1.332",
      "node_min": "18.14.0"
    }
    """#

    private func fixture(script: Bool = true, versions: String? = versionsJSON) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-agent-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if script { try "#!/usr/bin/env node\n".write(to: dir.appendingPathComponent("agent-runtime.mjs"), atomically: true, encoding: .utf8) }
        if let versions { try versions.write(to: dir.appendingPathComponent("versions.json"), atomically: true, encoding: .utf8) }
        return dir
    }

    // MARK: - Finding the bundle

    @Test("The agent-runtime folder is in crowd's resource bundle")
    func foundInResources() throws {
        let dir = try #require(AgentRuntimeBundle.directory(env: [:]))
        #expect(dir.lastPathComponent == "agent-runtime")
        // Its committed README is always there, npm or not.
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("README.md").path))
    }

    /// Runs when this checkout has built the bundle (`make daemon` with npm);
    /// CI's universal build checks the release copy.
    @Test("A built bundle's versions.json decodes and speaks this crowd's protocol",
          .enabled(if: AgentRuntimeBundle.directory(env: [:]).map {
              FileManager.default.fileExists(atPath: $0.appendingPathComponent("versions.json").path)
          } ?? false))
    func builtBundleDecodes() throws {
        let bundle = try AgentRuntimeBundle.load(env: [:]).get()
        #expect(bundle.problem == nil)
        #expect(bundle.versions.protocolVersion == AgentRuntimeBundle.protocolVersion)
        #expect(AgentRuntimeVersion(bundle.versions.sdkVersion) != nil)
        #expect(AgentRuntimeVersion(bundle.versions.claudeCodeVersion) != nil)
        #expect(AgentRuntimeVersion(bundle.versions.nodeMin) == AgentRuntimeHost.defaultNodeMinimum)
        #expect(FileManager.default.fileExists(atPath: bundle.script.path))
    }

    @Test("CROW_AGENT_RUNTIME_DIR overrides the resource bundle")
    func devOverride() throws {
        let dir = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let found = AgentRuntimeBundle.directory(
            env: ["CROW_AGENT_RUNTIME_DIR": " \(dir.path) "], resources: { Issue.record("read resources"); return nil })
        #expect(found?.standardizedFileURL.path == dir.standardizedFileURL.path)
        #expect(AgentRuntimeBundle.directory(env: ["CROW_AGENT_RUNTIME_DIR": ""], resources: { nil }) == nil)
    }

    @Test("versions.json decodes; a missing or unreadable bundle says why")
    func load() throws {
        let good = try fixture()
        defer { try? FileManager.default.removeItem(at: good) }
        let bundle = try AgentRuntimeBundle.load(directory: good).get()
        #expect(bundle.versions == AgentRuntimeVersions(
            protocolVersion: 1, sdkVersion: "0.3.332", claudeCodeVersion: "2.1.332", nodeMin: "18.14.0"))
        #expect(bundle.script.lastPathComponent == "agent-runtime.mjs")
        #expect(bundle.problem == nil)
        // A bundle built before crow#1872 names no Codex floor: crowd's own applies.
        #expect(bundle.versions.codexMin == nil)
        #expect(bundle.versions.codexFloor == AgentRuntimeHost.codexMinimum)

        #expect(AgentRuntimeBundle.load(directory: nil) == .failure(.missing))
        let noScript = try fixture(script: false)
        let noVersions = try fixture(versions: nil)
        let garbage = try fixture(versions: "{not json")
        defer { for d in [noScript, noVersions, garbage] { try? FileManager.default.removeItem(at: d) } }
        #expect(AgentRuntimeBundle.load(directory: noScript) == .failure(.missing))
        #expect(AgentRuntimeBundle.load(directory: noVersions) == .failure(.missing))
        #expect(AgentRuntimeBundle.load(directory: garbage) == .failure(.unreadableVersions))

        let status = AgentRuntimeBundle.status(.failure(.missing))
        #expect(!status.present && status.problem?.contains("bundle is missing") == true)
    }

    @Test("A bundle that speaks another protocol is present but not usable")
    func bundleProtocolMismatch() throws {
        let dir = try fixture(versions: Self.versionsJSON.replacingOccurrences(of: "\"protocol\": 1", with: "\"protocol\": 9"))
        defer { try? FileManager.default.removeItem(at: dir) }
        let loaded = AgentRuntimeBundle.load(directory: dir)
        let status = AgentRuntimeBundle.status(loaded)
        #expect(status.present && status.protocolVersion == 9)
        #expect(status.problem?.contains("protocol 9") == true)
    }

    @Test("The sidecar speaks the runtime event contract's version, and so does crowd")
    func sidecarProtocolMatchesContract() throws {
        #expect(AgentRuntimeBundle.protocolVersion == AgentRuntimeProtocol.version)
        let bridge = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("agent-runtime/bridge.mjs")
        let source = try String(contentsOf: bridge, encoding: .utf8)
        let match = try #require(source.firstMatch(of: #/export const PROTOCOL_VERSION = (\d+);/#))
        #expect(Int(match.1) == AgentRuntimeProtocol.version,
                "bridge.mjs PROTOCOL_VERSION and AgentRuntimeProtocol.version must change together")
    }

    @Test("The sidecar strips the same parent-session variables crowd does (crow#1616)")
    func sidecarStripListMatchesCrowd() throws {
        let bridge = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("agent-runtime/bridge.mjs")
        let source = try String(contentsOf: bridge, encoding: .utf8)
        let block = try #require(source.firstMatch(of: #/export const INHERITED_SESSION_VARS = \[([^\]]*)\];/#))
        let names = String(block.1).matches(of: #/'([A-Z_]+)'/#).map { String($0.1) }
        #expect(names == AgentRuntimeEnvironment.parentSessionVariables,
                "bridge.mjs INHERITED_SESSION_VARS and AgentRuntimeEnvironment.parentSessionVariables must match")
        #expect(!names.contains("CLAUDE_CODE_ENTRYPOINT"))
        let prefixBlock = try #require(source.firstMatch(of: #/export const HOST_TERMINAL_VAR_PREFIXES = \[([^\]]*)\];/#))
        let prefixes = String(prefixBlock.1).matches(of: #/'([A-Z_]+)'/#).map { String($0.1) }
        #expect(prefixes == AgentRuntimeEnvironment.hostTerminalVariablePrefixes,
                "bridge.mjs HOST_TERMINAL_VAR_PREFIXES and AgentRuntimeEnvironment.hostTerminalVariablePrefixes must match (crow#1797)")
    }
}

/// The host check behind `agent-runtime-status` (crow#1615), with a fake host.
@Suite("AgentRuntimeStatus")
struct AgentRuntimeStatusTests {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _runs: [String] = []
        var runs: [String] { lock.withLock { _runs } }
        func add(_ s: String) { lock.withLock { _runs.append(s) } }
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [String] = []
        var all: [String] { lock.withLock { _all } }
        func add(_ s: String) { lock.withLock { _all.append(s) } }
    }

    /// Holds the fake `--version` runs until released.
    actor Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            for w in waiters { w.resume() }
            waiters = []
        }
    }

    static let versions = AgentRuntimeVersions(
        protocolVersion: 1, sdkVersion: "0.3.332", claudeCodeVersion: "2.1.332", nodeMin: "18.14.0")
    static let bundle = AgentRuntimeBundle(directory: URL(fileURLWithPath: "/crowd/agent-runtime"), versions: versions)
    /// A bundle whose runner starts Codex too (crow#1872).
    static let codexBundle = AgentRuntimeBundle(
        directory: URL(fileURLWithPath: "/crowd/agent-runtime"),
        versions: AgentRuntimeVersions(
            protocolVersion: 1, sdkVersion: "0.3.332", claudeCodeVersion: "2.1.332", nodeMin: "18.14.0",
            harnesses: ["claude", "codex"]))

    private func host(
        bundle: Result<AgentRuntimeBundle, AgentRuntimeBundle.LoadError> = .success(bundle),
        node: String? = "/usr/local/bin/node", nodeVersion: String = "v22.11.0\n",
        claude: String? = "/Users/op/.local/bin/claude", claudeVersion: String = "2.1.332 (Claude Code)\n",
        codex: String? = nil, codexVersion: String = "codex-cli 0.171.0\n",
        calls: Calls = Calls(), gate: Gate? = nil
    ) -> AgentRuntimeStatusService.Host {
        AgentRuntimeStatusService.Host(
            loadBundle: { bundle },
            findNode: { node },
            findClaude: { claude },
            findCodex: { codex },
            run: { binary, arg, timeout in
                calls.add("\((binary as NSString).lastPathComponent) \(arg) \(timeout.components.seconds)")
                await gate?.wait()
                switch (binary as NSString).lastPathComponent {
                case "node": return nodeVersion
                case "codex": return codexVersion
                default: return claudeVersion
                }
            })
    }

    @Test("A ready host: versions reported, node checked within 5 s and claude within 20 s")
    func ready() async {
        let calls = Calls()
        let lines = Lines()
        let service = AgentRuntimeStatusService(host: host(calls: calls), log: { lines.add($0) })
        let status = await service.status()
        #expect(status.ready)
        #expect(status.node.version == "v22.11.0" && status.claude.version == "2.1.332")
        #expect(Set(calls.runs) == ["node --version 5", "claude --version 20"])
        #expect(lines.all == ["Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code 2.1.332."])
    }

    @Test("Old Node or no claude: not ready, with one clear log line")
    func notReady() async {
        let lines = Lines()
        let old = await AgentRuntimeStatusService(host: host(nodeVersion: "v18.13.0"), log: { lines.add($0) }).status()
        #expect(!old.ready && !old.node.ok)
        let noClaude = await AgentRuntimeStatusService(host: host(claude: nil), log: { lines.add($0) }).status()
        #expect(!noClaude.ready && !noClaude.claude.found)
        #expect(lines.all.count == 2)
        #expect(lines.all.allSatisfy { $0.hasPrefix("WARNING: Agent SDK runtime not ready: ") })
        #expect(lines.all[0].contains("v18.13.0 is older than 18.14.0"))
        #expect(lines.all[1].contains("`claude`"))
    }

    @Test("An older Claude Code warns but stays ready; one below the floor or a missing bundle is not ready")
    func warningsAndBundle() async {
        let older = await AgentRuntimeStatusService(host: host(claudeVersion: "2.1.330 (Claude Code)"), log: { _ in }).status()
        #expect(older.ready && older.claude.warning?.contains("2.1.330") == true)

        // Below AgentRuntimeHost.claudeMinimum the runner's query can't start (crow#1759).
        let tooOld = await AgentRuntimeStatusService(host: host(claudeVersion: "2.1.300 (Claude Code)"), log: { _ in }).status()
        #expect(!tooOld.ready && tooOld.claude.problem?.contains("2.1.300 is older than 2.1.327") == true)

        let missing = await AgentRuntimeStatusService(host: host(bundle: .failure(.missing)), log: { _ in }).status()
        #expect(!missing.ready && !missing.bundle.present)
        // Without versions.json there's no Claude Code version to warn against.
        #expect(missing.claude.warning == nil)
    }

    // MARK: - Codex (crow#1872)

    @Test("versions.json's codex_min decodes; the floor is crowd's or the bundle's, whichever is newer")
    func codexMin() throws {
        let json = AgentRuntimeBundleTests.versionsJSON
            .replacingOccurrences(of: "\"node_min\"", with: "\"codex_min\": \"0.180.0\", \"node_min\"")
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-agent-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "#!/usr/bin/env node\n".write(to: dir.appendingPathComponent("agent-runtime.mjs"), atomically: true, encoding: .utf8)
        try json.write(to: dir.appendingPathComponent("versions.json"), atomically: true, encoding: .utf8)
        let versions = try AgentRuntimeBundle.load(directory: dir).get().versions
        #expect(versions.codexMin == "0.180.0")
        #expect(versions.codexFloor == AgentRuntimeVersion("0.180.0"))
        #expect(AgentRuntimeBundle.status(.success(AgentRuntimeBundle(directory: dir, versions: versions))).codexMin == "0.180.0")
        // A bundle whose client floor is older than crowd's never lowers it.
        var older = versions
        older.codexMin = "0.166.0"
        #expect(older.codexFloor == AgentRuntimeHost.codexMinimum)
        older.codexMin = "garbage"
        #expect(older.codexFloor == AgentRuntimeHost.codexMinimum)
    }

    /// crow#1872 review: the build writes the runner's `--check` list into
    /// versions.json, and new-session and the host check read it from there.
    @Test("versions.json's harnesses decode; a bundle that names none, or no bundle, runs Claude only")
    func runnerHarnesses() throws {
        let json = AgentRuntimeBundleTests.versionsJSON
            .replacingOccurrences(of: "\"node_min\"", with: "\"harnesses\": [\"claude\", \"codex\"], \"node_min\"")
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-agent-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "#!/usr/bin/env node\n".write(to: dir.appendingPathComponent("agent-runtime.mjs"), atomically: true, encoding: .utf8)
        try json.write(to: dir.appendingPathComponent("versions.json"), atomically: true, encoding: .utf8)
        let loaded = AgentRuntimeBundle.load(directory: dir)
        #expect(try loaded.get().versions.harnesses == ["claude", "codex"])
        #expect(AgentRuntimeBundle.runnerHarnesses(loaded) == ["claude", "codex"])
        let status = AgentRuntimeBundle.status(loaded)
        #expect(status.harnesses == ["claude", "codex"] && status.runs(.codex))

        let older = AgentRuntimeBundle(directory: dir, versions: Self.versions)
        #expect(older.versions.harnesses == nil)
        #expect(AgentRuntimeBundle.runnerHarnesses(.success(older)) == ["claude"])
        #expect(!AgentRuntimeBundle.status(.success(older)).runs(.codex))
        #expect(AgentRuntimeBundle.runnerHarnesses(.failure(.missing)) == ["claude"])
    }

    @Test("Codex beside Claude Code: checked within 20 s, reported in the log line and the payload")
    func codexBesideClaude() async throws {
        let calls = Calls()
        let lines = Lines()
        let service = AgentRuntimeStatusService(
            host: host(bundle: .success(Self.codexBundle), codex: "/Users/op/.local/bin/codex", calls: calls),
            log: { lines.add($0) })
        let status = await service.status()
        #expect(status.ready && status.ready(for: .claude) && status.ready(for: .codex))
        #expect(status.codex.version == "0.171.0" && status.codex.ok)
        #expect(Set(calls.runs) == ["node --version 5", "claude --version 20", "codex --version 20"])
        #expect(lines.all == [
            "Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code 2.1.332, Codex 0.171.0.",
        ])
        let json = status.json
        #expect(json["harnesses"] == .object(["claude": .bool(true), "codex": .bool(true)]))
        let codex = try #require(json["codex"]?.objectValue)
        #expect(codex["version"] == .string("0.171.0") && codex["ok"] == .bool(true))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(JSONValue.object(json)), as: UTF8.self)
        #expect(!text.contains("/Users/"))
    }

    @Test("A host with Codex and no Claude Code is ready for Codex only")
    func codexWithoutClaude() async {
        let lines = Lines()
        let status = await AgentRuntimeStatusService(
            host: host(bundle: .success(Self.codexBundle), claude: nil, codex: "/opt/codex"), log: { lines.add($0) }).status()
        #expect(status.ready)
        #expect(status.ready(for: .codex) && !status.ready(for: .claude))
        #expect(status.problems.isEmpty)
        #expect(status.problems(for: .claude).contains { $0.contains("`claude`") })
        #expect(lines.all == [
            "Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code not ready, Codex 0.171.0.",
        ])
    }

    @Test("A Codex below the floor is found but can't run, and says so; Claude Code still runs")
    func codexTooOld() async {
        let status = await AgentRuntimeStatusService(
            host: host(bundle: .success(Self.codexBundle), codex: "/opt/codex", codexVersion: "codex-cli 0.160.0\n"),
            log: { _ in }).status()
        #expect(status.ready && !status.ready(for: .codex))
        #expect(status.codex.found && !status.codex.ok)
        #expect(status.codex.problem?.contains("0.160.0 is older than 0.171.0") == true)
        #expect(status.problems(for: .codex).contains { $0.contains("0.160.0 is older than 0.171.0") })
        // Found but unusable while Claude Code runs: a warning, not a problem.
        #expect(status.warnings.contains { $0.contains("0.160.0") })

        let noCodex = await AgentRuntimeStatusService(host: host(bundle: .success(Self.codexBundle)), log: { _ in }).status()
        #expect(!noCodex.codex.found)
        #expect(noCodex.problems(for: .codex).contains { $0.contains("`codex`") })
        #expect(noCodex.warnings.isEmpty)
    }

    /// crow#1872 review: until the bundle's runner starts Codex (crow#1870),
    /// a working `codex` on the host doesn't make Codex ready, and the status
    /// says why instead of listing Codex as runnable.
    @Test("A runner that starts Claude only: an installed Codex isn't ready, and the status says why")
    func codexWithAClaudeOnlyRunner() async throws {
        let lines = Lines()
        let refusal = "This Crow's SDK runtime runner can't start codex (it runs claude)."
        let status = await AgentRuntimeStatusService(
            host: host(codex: "/opt/codex"), log: { lines.add($0) }).status()
        #expect(status.ready && status.ready(for: .claude) && !status.ready(for: .codex))
        #expect(status.codex.ok)
        #expect(status.problems(for: .codex) == [refusal])
        #expect(status.warnings == [refusal])
        #expect(lines.all == [
            "Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code 2.1.332, Codex 0.171.0. "
                + "Warning: " + refusal,
        ])
        let json = status.json
        #expect(json["harnesses"] == .object(["claude": .bool(true), "codex": .bool(false)]))
        #expect(try #require(json["bundle"]?.objectValue)["harnesses"] == .null)

        // Codex and no Claude Code: nothing can run.
        let codexOnly = await AgentRuntimeStatusService(
            host: host(claude: nil, codex: "/opt/codex"), log: { _ in }).status()
        #expect(!codexOnly.ready)
        #expect(codexOnly.problems.contains(refusal))

        let listed = await AgentRuntimeStatusService(
            host: host(bundle: .success(Self.codexBundle), codex: "/opt/codex"), log: { _ in }).status()
        #expect(try #require(listed.json["bundle"]?.objectValue)["harnesses"]
            == .array([.string("claude"), .string("codex")]))
    }

    @Test("Cached until refresh; concurrent asks share one check; the log repeats only on change")
    func caching() async throws {
        let calls = Calls()
        let lines = Lines()
        let gate = Gate()
        let service = AgentRuntimeStatusService(host: host(calls: calls, gate: gate), log: { lines.add($0) })
        let first = Task { await service.status() }
        for _ in 0..<1000 where calls.runs.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        // A refresh while that check runs joins it instead of starting another.
        let second = Task { await service.status(refresh: true) }
        for _ in 0..<1000 where await service.joinedChecks < 1 { try await Task.sleep(for: .milliseconds(2)) }
        await gate.release()
        _ = await (first.value, second.value)
        #expect(calls.runs.count == 2)
        _ = await service.status()
        #expect(calls.runs.count == 2)
        _ = await service.status(refresh: true)
        #expect(calls.runs.count == 4)
        #expect(lines.all.count == 1)
    }

    @Test("The payload has the ticket's shape and no absolute path")
    func json() async throws {
        let status = await AgentRuntimeStatusService(host: host(), log: { _ in }).status()
        let json = status.json
        #expect(json["ready"] == .bool(true))
        let bundle = try #require(json["bundle"]?.objectValue)
        #expect(bundle["present"] == .bool(true) && bundle["protocol"] == .int(1))
        #expect(bundle["sdk_version"] == .string("0.3.332") && bundle["claude_code_version"] == .string("2.1.332"))
        #expect(bundle["codex_min"] == .null)
        #expect(json["harnesses"] == .object(["claude": .bool(true), "codex": .bool(false)]))
        for key in ["node", "claude", "codex"] {
            let c = try #require(json[key]?.objectValue)
            #expect(Set(c.keys) == ["found", "version", "ok", "warning", "problem"])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(JSONValue.object(json)), as: UTF8.self)
        #expect(!text.contains("/usr/local") && !text.contains("/Users/") && !text.contains("/crowd/"))
    }

    @Test("agent-runtime-status answers, refreshes on request, and refuses a bad refresh")
    func rpc() async throws {
        let calls = Calls()
        let service = AgentRuntimeStatusService(host: host(calls: calls), log: { _ in })
        let appState = await MainActor.run { AppState() }
        let router = CommandRouter(handlers: makeAgentRuntimeHandlers(
            status: service, appState: appState, agentRuntime: nil))
        let first = await router.handle(request: JSONRPCRequest(id: 1, method: "agent-runtime-status", params: [:]))
        #expect(first.result?["ready"] == .bool(true))
        _ = await router.handle(request: JSONRPCRequest(id: 2, method: "agent-runtime-status", params: [:]))
        #expect(calls.runs.count == 2)
        _ = await router.handle(request: JSONRPCRequest(
            id: 3, method: "agent-runtime-status", params: ["refresh": .bool(true)]))
        #expect(calls.runs.count == 4)
        let bad = await router.handle(request: JSONRPCRequest(
            id: 4, method: "agent-runtime-status", params: ["refresh": .string("yes")]))
        #expect(bad.error?.code == RPCErrorCode.invalidParams)

        let off = CommandRouter(handlers: makeAgentRuntimeHandlers(
            status: nil, appState: appState, agentRuntime: nil))
        let none = await off.handle(request: JSONRPCRequest(id: 5, method: "agent-runtime-status", params: [:]))
        #expect(none.error != nil)
    }
}
