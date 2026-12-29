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
    /// One whose runner starts OpenCode as well (crow#2037).
    static let opencodeBundle = AgentRuntimeBundle(
        directory: URL(fileURLWithPath: "/crowd/agent-runtime"),
        versions: AgentRuntimeVersions(
            protocolVersion: 1, sdkVersion: "0.3.332", claudeCodeVersion: "2.1.332", nodeMin: "18.14.0",
            opencodeMin: "2.6.7", harnesses: ["claude", "codex", "opencode"]))

    /// One whose runner starts Grok Build as well (crow#2042).
    static let grokBundle = AgentRuntimeBundle(
        directory: URL(fileURLWithPath: "/crowd/agent-runtime"),
        versions: AgentRuntimeVersions(
            protocolVersion: 1, sdkVersion: "0.3.332", claudeCodeVersion: "2.1.332", nodeMin: "18.14.0",
            opencodeMin: "2.6.7", grokMin: ["1.0.122", "2.0.31"], harnesses: ["claude", "codex", "opencode", "grok"]))

    /// One whose runner starts Antigravity as well (crow#2044).
    static let antigravityBundle = AgentRuntimeBundle(
        directory: URL(fileURLWithPath: "/crowd/agent-runtime"),
        versions: AgentRuntimeVersions(
            protocolVersion: 1, sdkVersion: "0.3.332", claudeCodeVersion: "2.1.332", nodeMin: "18.14.0",
            antigravityMin: "1.6.1", harnesses: ["claude", "codex", "opencode", "grok", "antigravity"]))

    private func host(
        bundle: Result<AgentRuntimeBundle, AgentRuntimeBundle.LoadError> = .success(bundle),
        node: String? = "/usr/local/bin/node", nodeVersion: String = "v22.11.0\n",
        claude: String? = "/Users/op/.local/bin/claude", claudeVersion: String = "2.1.332 (Claude Code)\n",
        codex: String? = nil, codexVersion: String = "codex-cli 0.171.0\n",
        account: String = Self.signedOut,
        opencode: String? = nil, opencodeVersion: String = "opencode v2.6.7\n",
        opencodeAccount: String = Self.opencodeSignedOut,
        grok: String? = nil, grokVersion: String = "grok 2.0.31 (6601fc1d2a9d, public 1.0.122) [unified]\n",
        grokAccount: String = Self.grokSignedIn,
        antigravity: String? = nil, antigravityVersion: String = "1.6.5\n",
        antigravityAccount: String = Self.antigravitySignedIn,
        calls: Calls = Calls(), gate: Gate? = nil, probeGate: Gate? = nil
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
                case "opencode": return opencodeVersion
                case "grok": return grokVersion
                case "agy": return antigravityVersion
                default: return claudeVersion
                }
            },
            probeCodexAccount: { node, runner, codex, timeout in
                calls.add("probe \(node) \(runner) --codex-account \(codex) \(timeout.components.seconds)")
                await probeGate?.wait()
                return account
            },
            findOpencode: { opencode },
            probeOpencodeAccount: { node, runner, opencode, timeout in
                calls.add("probe \(node) \(runner) --opencode-account \(opencode) \(timeout.components.seconds)")
                await probeGate?.wait()
                return opencodeAccount
            },
            findGrok: { grok },
            probeGrokAccount: { node, runner, grok, timeout in
                calls.add("probe \(node) \(runner) --grok-account \(grok) \(timeout.components.seconds)")
                await probeGate?.wait()
                return grokAccount
            },
            findAntigravity: { antigravity },
            probeAntigravityAccount: { node, runner, agy, timeout in
                calls.add("probe \(node) \(runner) --antigravity-account \(agy) \(timeout.components.seconds)")
                await probeGate?.wait()
                return antigravityAccount
            })
    }

    /// The bundle runner's `--antigravity-account` answers (crow#2044), in the
    /// shape `probeAntigravityAccount` prints (`antigravity-profile.test.mjs`).
    static let antigravitySignedIn = #"{"type":"antigravity_account","ok":true,"antigravity_version":"1.6.5","state":"signed_in","sign_in_command":"agy login","problem":null}"#

    /// The bundle runner's `--grok-account` answers (crow#2042), in the shape
    /// `probeGrokAccount` prints (`grok-profile.test.mjs`).
    static let grokSignedIn = #"{"type":"grok_account","ok":true,"grok_version":"2.0.31","state":"signed_in","sign_in_command":"grok login","problem":null}"#

    /// The bundle runner's `--opencode-account` answers (crow#2037), in the
    /// shape a scratch OpenCode 2.6.7 gave.
    static let opencodeSignedOut = #"{"type":"opencode_account","ok":true,"opencode_version":"2.6.7","state":"signed_out","providers":[],"sign_in_command":"OPENCODE_DB=x opencode auth login --standalone","problem":null}"#
    static let opencodeSignedIn = #"{"type":"opencode_account","ok":true,"opencode_version":"2.6.7","state":"signed_in","providers":[{"name":"Anthropic","source":"stored"},{"name":"OpenAI","source":"environment","variable":"OPENAI_API_KEY"}],"sign_in_command":"OPENCODE_DB=x opencode auth login --standalone","problem":null}"#

    /// The bundle runner's `--codex-account` answers (crow#1875), hand-written
    /// from the shape a scratch Codex 0.171.0 printed signed out. The signed-in
    /// and usage answers are hand-written: no test signs a Codex in.
    static let signedOut = #"{"type":"codex_account","ok":true,"codex_version":"0.171.0","state":"signed_out","method":null,"plan_type":null,"requires_openai_auth":true,"usage":null,"problem":null}"#
    static let signedIn = "(node:1) ExperimentalWarning: a warning Node printed first\n"
        + #"{"type":"codex_account","ok":true,"codex_version":"0.171.0","state":"signed_in","method":"chatgpt","plan_type":"pro","requires_openai_auth":true,"usage":{"rate_limits":[{"window":"seven_day","status":"allowed","used_percent":41,"resets_at":"2099-12-28T09:00:00Z"},{"window":"five_hour","status":"allowed","used_percent":82,"resets_at":"2026-12-22T15:00:00Z"}],"rate_limits_available":true},"problem":null}"#
    static let apiKey = #"{"type":"codex_account","ok":true,"codex_version":"0.171.0","state":"signed_in","method":"apiKey","plan_type":null,"requires_openai_auth":true,"usage":null,"problem":null}"#
    static let refused = #"{"type":"codex_account","ok":false,"codex_version":null,"state":null,"method":null,"plan_type":null,"requires_openai_auth":null,"usage":null,"problem":"Codex's app-server didn't start: spawn ENOENT"}"#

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
    @Test("versions.json's harnesses decode; a bundle that names none runs Claude only")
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
        let status = AgentRuntimeBundle.status(loaded)
        #expect(status.harnesses == ["claude", "codex"] && status.runs(.codex))

        let older = AgentRuntimeBundle(directory: dir, versions: Self.versions)
        #expect(older.versions.harnesses == nil)
        #expect(AgentRuntimeBundle.status(.success(older)).runnerHarnesses == ["claude"])
        #expect(!AgentRuntimeBundle.status(.success(older)).runs(.codex))
    }

    @Test("Codex beside Claude Code: checked within 20 s, reported in the log line and the payload")
    func codexBesideClaude() async throws {
        let calls = Calls()
        let lines = Lines()
        let service = AgentRuntimeStatusService(
            host: host(
                bundle: .success(Self.codexBundle), codex: "/Users/op/.local/bin/codex", account: Self.signedIn,
                calls: calls),
            log: { lines.add($0) })
        let status = await service.statusWithAccount()
        #expect(status.ready && status.ready(for: .claude) && status.ready(for: .codex))
        #expect(status.codex.version == "0.171.0" && status.codex.ok)
        #expect(Set(calls.runs) == [
            "node --version 5", "claude --version 20", "codex --version 20",
            // Then its sign-in (crow#1875), after the check.
            "probe /usr/local/bin/node /crowd/agent-runtime/agent-runner.mjs --codex-account /Users/op/.local/bin/codex 15",
        ])
        #expect(lines.all == [
            "Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code 2.1.332, Codex 0.171.0.",
            "Codex sign-in: signed in (chatgpt).",
        ])
        let json = status.json
        #expect(json["harnesses"] == .object(["claude": .bool(true), "codex": .bool(true), "opencode": .bool(false), "grok": .bool(false), "antigravity": .bool(false)]))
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
            host: host(bundle: .success(Self.codexBundle), claude: nil, codex: "/opt/codex"), log: { lines.add($0) })
            .statusWithAccount()
        #expect(status.ready)
        #expect(status.ready(for: .codex) && !status.ready(for: .claude))
        #expect(status.problems.isEmpty)
        #expect(status.problems(for: .claude).contains { $0.contains("`claude`") })
        #expect(lines.all == [
            "Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code not ready, Codex 0.171.0.",
            "WARNING: " + CodexAccountStatus.signedOutWarning,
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
        #expect(json["harnesses"] == .object(["claude": .bool(true), "codex": .bool(false), "opencode": .bool(false), "grok": .bool(false), "antigravity": .bool(false)]))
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

    // MARK: - OpenCode (crow#2037)

    @Test("OpenCode: its version, whether it starts here, and Crow's sign-ins, in the payload and the log")
    func opencodeReported() async throws {
        let calls = Calls()
        let lines = Lines()
        let status = await AgentRuntimeStatusService(
            host: host(
                bundle: .success(Self.opencodeBundle), opencode: "/opt/opencode", opencodeAccount: Self.opencodeSignedIn,
                calls: calls),
            log: { lines.add($0) }).statusWithAccount()
        #expect(status.ready(for: .opencode) && status.warnings.isEmpty)
        #expect(Set(calls.runs) == [
            "node --version 5", "claude --version 20", "opencode --version 20",
            "probe /usr/local/bin/node /crowd/agent-runtime/agent-runner.mjs --opencode-account /opt/opencode 15",
        ])
        #expect(lines.all == [
            "Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code 2.1.332, OpenCode 2.6.7.",
            "Crow's OpenCode sign-in: signed in (2 providers).",
        ])
        let json = status.json
        #expect(json["harnesses"] == .object(["claude": .bool(true), "codex": .bool(false), "opencode": .bool(true), "grok": .bool(false), "antigravity": .bool(false)]))
        #expect(json["opencode"]?.objectValue?["version"] == .string("2.6.7"))
        #expect(json["bundle"]?.objectValue?["opencode_min"] == .string("2.6.7"))
        let account = try #require(json["opencode_account"]?.objectValue)
        #expect(Set(account.keys) == ["state", "providers", "sign_in_command", "problem", "checked_at"])
        #expect(account["state"] == .string("signed_in") && account["problem"] == .null)
        #expect(account["sign_in_command"] == .string("OPENCODE_DB=x opencode auth login --standalone"))
        #expect(account["providers"] == .array([
            .object(["name": .string("Anthropic"), "source": .string("stored"), "variable": .null]),
            .object(["name": .string("OpenAI"), "source": .string("environment"), "variable": .string("OPENAI_API_KEY")]),
        ]))
    }

    @Test("Signed out, OpenCode stays ready with a warning that names the command; a probe that fails is a warning too")
    func opencodeSignedOutAndFailures() async throws {
        for (answer, says) in [
            (Self.opencodeSignedOut, "OPENCODE_DB=x opencode auth login --standalone"), ("", "didn't answer"),
            (#"{"type":"opencode_account","ok":false,"problem":"it broke"}"#, "it broke"),
        ] {
            let lines = Lines()
            let status = await AgentRuntimeStatusService(
                host: host(bundle: .success(Self.opencodeBundle), opencode: "/opt/opencode", opencodeAccount: answer),
                log: { lines.add($0) }).statusWithAccount()
            #expect(status.ready(for: .opencode) && status.problems(for: .opencode).isEmpty)
            #expect(status.warnings.count == 1 && status.warnings.first?.contains(says) == true, "\(status.warnings)")
            #expect(lines.all.last?.hasPrefix("WARNING: ") == true)
        }
    }

    @Test("OpenCode 1, none, or a runner that can't start it: not ready, with the reason, and no sign-in probe")
    func opencodeNotReady() async throws {
        let cases: [(AgentRuntimeStatusService.Host, String)] = [
            (host(bundle: .success(Self.opencodeBundle), opencode: "/opt/opencode", opencodeVersion: "1.1.29\n"),
             "OpenCode 1.1.29 is older than 2.6.7"),
            (host(bundle: .success(Self.opencodeBundle)), "was not found"),
            (host(bundle: .success(Self.codexBundle), opencode: "/opt/opencode"), "runner can't start opencode"),
        ]
        for (host, why) in cases {
            let calls = Calls()
            var counted = host
            counted.probeOpencodeAccount = { _, _, _, _ in calls.add("probe"); return Self.opencodeSignedIn }
            let status = await AgentRuntimeStatusService(host: counted, log: { _ in }).statusWithAccount()
            #expect(status.ready && !status.ready(for: .opencode))
            #expect(status.problems(for: .opencode).contains { $0.contains(why) }, "\(why)")
            #expect(calls.runs.isEmpty && status.json["opencode_account"] == .null)
        }
    }

    @Test("A session's start waits on neither sign-in probe; agent-runtime-status waits on both")
    func bothAccountsOffTheCheckPath() async throws {
        let probeGate = Gate()
        let calls = Calls()
        let service = AgentRuntimeStatusService(
            host: host(
                bundle: .success(Self.opencodeBundle), codex: "/opt/codex", account: Self.signedIn,
                opencode: "/opt/opencode", opencodeAccount: Self.opencodeSignedIn, calls: calls, probeGate: probeGate),
            log: { _ in })
        let status = await service.status()
        #expect(status.ready(for: .codex) && status.ready(for: .opencode))
        #expect(status.codexAccount == nil && status.opencodeAccount == nil)
        let rpc = Task { await service.statusWithAccount() }
        for _ in 0..<1000 where calls.runs.filter({ $0.hasPrefix("probe ") }).count < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        // Side by side: both were asked while both are held.
        #expect(calls.runs.filter { $0.hasPrefix("probe ") }.count == 2)
        await probeGate.release()
        let answered = await rpc.value
        #expect(answered.codexAccount?.state == .signedIn && answered.opencodeAccount?.state == .signedIn)
        // A recheck carries the last answer until its own probe is back.
        #expect(await service.status(refresh: true).opencodeAccount?.state == .signedIn)
    }

    @Test("versions.json's opencode_min raises crowd's floor and never lowers it")
    func opencodeFloor() {
        var versions = Self.opencodeBundle.versions
        #expect(versions.opencodeFloor == AgentRuntimeHost.opencodeMinimum)
        versions.opencodeMin = "2.9.0"
        #expect(versions.opencodeFloor == AgentRuntimeVersion("2.9.0"))
        for lower in ["2.0.0", "garbage", nil] {
            versions.opencodeMin = lower
            #expect(versions.opencodeFloor == AgentRuntimeHost.opencodeMinimum)
        }
    }

    // MARK: - Grok Build (crow#2042)

    @Test("Grok Build: its version, its floors, whether it starts here, and its sign-in, in the payload and the log")
    func grokReported() async throws {
        let calls = Calls()
        let lines = Lines()
        let status = await AgentRuntimeStatusService(
            host: host(bundle: .success(Self.grokBundle), grok: "/opt/grok", calls: calls),
            log: { lines.add($0) }).statusWithAccount()
        #expect(status.ready(for: .grok) && status.warnings.isEmpty)
        #expect(Set(calls.runs) == [
            "node --version 5", "claude --version 20", "grok --version 20",
            "probe /usr/local/bin/node /crowd/agent-runtime/agent-runner.mjs --grok-account /opt/grok 35",
        ])
        #expect(lines.all == [
            "Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code 2.1.332, Grok Build 2.0.31.",
            "Grok Build sign-in: signed in.",
        ])
        let json = status.json
        #expect(json["harnesses"]?.objectValue?["grok"] == .bool(true))
        #expect(json["grok"]?.objectValue?["version"] == .string("2.0.31"))
        #expect(json["bundle"]?.objectValue?["grok_min"] == .array([.string("1.0.122"), .string("2.0.31")]))
        let account = try #require(json["grok_account"]?.objectValue)
        #expect(Set(account.keys) == ["state", "sign_in_command", "problem", "checked_at"])
        #expect(account["state"] == .string("signed_in") && account["sign_in_command"] == .string("grok login"))
        #expect(account["problem"] == .null)
    }

    @Test("Signed out, or a probe that fails: Grok Build stays ready, with a warning")
    func grokSignedOutAndFailures() async throws {
        for (answer, says) in [
            (#"{"type":"grok_account","ok":true,"state":"signed_out","problem":null}"#, "run `grok login`"),
            ("", "didn't answer"), (#"{"type":"grok_account","ok":false,"problem":"it broke"}"#, "it broke"),
        ] {
            let lines = Lines()
            let status = await AgentRuntimeStatusService(
                host: host(bundle: .success(Self.grokBundle), grok: "/opt/grok", grokAccount: answer),
                log: { lines.add($0) }).statusWithAccount()
            #expect(status.ready(for: .grok) && status.problems(for: .grok).isEmpty)
            #expect(status.warnings.count == 1 && status.warnings.first?.contains(says) == true, "\(status.warnings)")
            #expect(lines.all.last?.hasPrefix("WARNING: ") == true)
        }
    }

    @Test("Grok Build below its major's floor, none, or a runner that can't start it: not ready, and no sign-in probe")
    func grokNotReady() async throws {
        let cases: [(AgentRuntimeStatusService.Host, String)] = [
            (host(bundle: .success(Self.grokBundle), grok: "/opt/grok", grokVersion: "grok 1.0.98 (abc)\n"),
             "Grok Build 1.0.98 is older than 1.0.122"),
            (host(bundle: .success(Self.grokBundle), grok: "/opt/grok", grokVersion: "grok 2.0.7 (abc) [unified]\n"),
             "Grok Build 2.0.7 is older than 2.0.31"),
            (host(bundle: .success(Self.grokBundle)), "was not found"),
            (host(bundle: .success(Self.opencodeBundle), grok: "/opt/grok"), "runner can't start grok"),
        ]
        for (host, why) in cases {
            let calls = Calls()
            var counted = host
            counted.probeGrokAccount = { _, _, _, _ in calls.add("probe"); return Self.grokSignedIn }
            let status = await AgentRuntimeStatusService(host: counted, log: { _ in }).statusWithAccount()
            #expect(status.ready && !status.ready(for: .grok))
            #expect(status.problems(for: .grok).contains { $0.contains(why) }, "\(why)")
            #expect(calls.runs.isEmpty && status.json["grok_account"] == .null)
        }
    }

    @Test("A session's start doesn't wait on Grok Build's sign-in probe")
    func grokAccountOffTheCheckPath() async throws {
        let probeGate = Gate()
        let service = AgentRuntimeStatusService(
            host: host(bundle: .success(Self.grokBundle), grok: "/opt/grok", probeGate: probeGate), log: { _ in })
        let status = await service.status()
        #expect(status.ready(for: .grok) && status.grokAccount == nil)
        await probeGate.release()
        #expect(await service.statusWithAccount().grokAccount?.state == .signedIn)
        #expect(await service.status(refresh: true).grokAccount?.state == .signedIn)
    }

    @Test("versions.json's grok_min raises crowd's floor for its major and never lowers one")
    func grokFloors() {
        var versions = Self.grokBundle.versions
        #expect(versions.grokFloors == AgentRuntimeHost.grokMinimums)
        versions.grokMin = ["1.0.122", "2.4.0"]
        #expect(versions.grokFloors.map(\.description) == ["1.0.122", "2.4.0"])
        for lower in [["1.0.0", "2.0.0"], ["garbage"], [], nil] as [[String]?] {
            versions.grokMin = lower
            #expect(versions.grokFloors == AgentRuntimeHost.grokMinimums, "\(lower ?? [])")
        }
    }

    // MARK: - Antigravity (crow#2044)

    @Test("Antigravity: its version, its floor, whether it starts here, and its sign-in, in the payload and the log")
    func antigravityReported() async throws {
        let calls = Calls()
        let lines = Lines()
        let status = await AgentRuntimeStatusService(
            host: host(bundle: .success(Self.antigravityBundle), antigravity: "/opt/agy", calls: calls),
            log: { lines.add($0) }).statusWithAccount()
        #expect(status.ready(for: .antigravity) && status.warnings.isEmpty)
        #expect(Set(calls.runs) == [
            "node --version 5", "claude --version 20", "agy --version 20",
            "probe /usr/local/bin/node /crowd/agent-runtime/agent-runner.mjs --antigravity-account /opt/agy 25",
        ])
        #expect(lines.all == [
            "Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code 2.1.332, Antigravity 1.6.5.",
            "Antigravity sign-in: signed in.",
        ])
        let json = status.json
        #expect(json["harnesses"]?.objectValue?["antigravity"] == .bool(true))
        #expect(json["antigravity"]?.objectValue?["version"] == .string("1.6.5"))
        #expect(json["bundle"]?.objectValue?["antigravity_min"] == .string("1.6.1"))
        let account = try #require(json["antigravity_account"]?.objectValue)
        #expect(Set(account.keys) == ["state", "sign_in_command", "problem", "checked_at"])
        #expect(account["state"] == .string("signed_in") && account["sign_in_command"] == .string("agy login"))
        #expect(account["problem"] == .null)
    }

    @Test("Signed out, or a probe that fails: Antigravity stays ready, with a warning")
    func antigravitySignedOutAndFailures() async throws {
        for (answer, says) in [
            (#"{"type":"antigravity_account","ok":true,"state":"signed_out","problem":null}"#, "run `agy login`"),
            ("", "didn't answer"), (#"{"type":"antigravity_account","ok":false,"problem":"it broke"}"#, "it broke"),
        ] {
            let lines = Lines()
            let status = await AgentRuntimeStatusService(
                host: host(bundle: .success(Self.antigravityBundle), antigravity: "/opt/agy", antigravityAccount: answer),
                log: { lines.add($0) }).statusWithAccount()
            #expect(status.ready(for: .antigravity) && status.problems(for: .antigravity).isEmpty)
            #expect(status.warnings.count == 1 && status.warnings.first?.contains(says) == true, "\(status.warnings)")
            #expect(lines.all.last?.hasPrefix("WARNING: ") == true)
        }
    }

    @Test("Antigravity below its floor, none, or a runner that can't start it: not ready, and no sign-in probe")
    func antigravityNotReady() async throws {
        let cases: [(AgentRuntimeStatusService.Host, String)] = [
            (host(bundle: .success(Self.antigravityBundle), antigravity: "/opt/agy", antigravityVersion: "1.6.0\n"),
             "Antigravity 1.6.0 is older than 1.6.1"),
            (host(bundle: .success(Self.antigravityBundle), antigravity: "/opt/agy", antigravityVersion: ""),
             "reported no version"),
            (host(bundle: .success(Self.antigravityBundle)), "was not found"),
            (host(bundle: .success(Self.grokBundle), antigravity: "/opt/agy"), "runner can't start antigravity"),
        ]
        for (host, why) in cases {
            let calls = Calls()
            var counted = host
            counted.probeAntigravityAccount = { _, _, _, _ in calls.add("probe"); return Self.antigravitySignedIn }
            let status = await AgentRuntimeStatusService(host: counted, log: { _ in }).statusWithAccount()
            #expect(status.ready && !status.ready(for: .antigravity))
            #expect(status.problems(for: .antigravity).contains { $0.contains(why) }, "\(why)")
            #expect(calls.runs.isEmpty && status.json["antigravity_account"] == .null)
        }
    }

    @Test("A session's start doesn't wait on Antigravity's sign-in probe")
    func antigravityAccountOffTheCheckPath() async throws {
        let probeGate = Gate()
        let service = AgentRuntimeStatusService(
            host: host(bundle: .success(Self.antigravityBundle), antigravity: "/opt/agy", probeGate: probeGate), log: { _ in })
        let status = await service.status()
        #expect(status.ready(for: .antigravity) && status.antigravityAccount == nil)
        await probeGate.release()
        #expect(await service.statusWithAccount().antigravityAccount?.state == .signedIn)
        #expect(await service.status(refresh: true).antigravityAccount?.state == .signedIn)
    }

    @Test("versions.json's antigravity_min raises crowd's floor and never lowers it")
    func antigravityFloor() {
        var versions = Self.antigravityBundle.versions
        #expect(versions.antigravityFloor == AgentRuntimeHost.antigravityMinimum)
        versions.antigravityMin = "1.7.2"
        #expect(versions.antigravityFloor.description == "1.7.2")
        for lower in ["1.5.0", "garbage", nil] as [String?] {
            versions.antigravityMin = lower
            #expect(versions.antigravityFloor == AgentRuntimeHost.antigravityMinimum, "\(lower ?? "nil")")
        }
    }

    // MARK: - Codex sign-in and usage (crow#1875)

    @Test("A Codex it can start is asked for its sign-in by the bundle's runner, within 15 s")
    func codexAccountSignedIn() async throws {
        let calls = Calls()
        let lines = Lines()
        let ledger = CodexUsageLedger()
        let service = AgentRuntimeStatusService(
            host: host(bundle: .success(Self.codexBundle), codex: "/opt/codex", account: Self.signedIn, calls: calls),
            codexUsage: ledger, log: { lines.add($0) })
        let status = await service.statusWithAccount()
        #expect(calls.runs.contains(
            "probe /usr/local/bin/node /crowd/agent-runtime/agent-runner.mjs --codex-account /opt/codex 15"))
        let account = try #require(status.codexAccount)
        #expect(account.state == .signedIn && account.method == "chatgpt" && account.planType == "pro")
        #expect(account.warning == nil)
        #expect(status.warnings.isEmpty)
        #expect(lines.all == [
            "Agent SDK runtime ready: protocol 1, SDK 0.3.332, Node v22.11.0, Claude Code 2.1.332, Codex 0.171.0.",
            "Codex sign-in: signed in (chatgpt).",
        ])
        // The probe's windows are the ledger's first readings.
        #expect(ledger.snapshot().map(\.limit.window) == ["five_hour", "seven_day"])

        let json = status.json(codexUsage: ledger.snapshot())
        let payload = try #require(json["codex_account"]?.objectValue)
        #expect(payload["state"] == .string("signed_in"))
        #expect(payload["method"] == .string("chatgpt") && payload["plan_type"] == .string("pro"))
        #expect(payload["problem"] == .null)
        let usage = try #require(payload["usage"]?.arrayValue).compactMap(\.objectValue)
        #expect(usage.map { $0["window"] } == [.string("five_hour"), .string("seven_day")])
        #expect(usage.map { $0["used_percent"] } == [.double(82), .double(41)])
        #expect(usage.first?["status"] == .string("allowed"))
        #expect(usage.first?["resets_at"] == .string("2026-12-22T15:00:00Z"))
        #expect(usage.allSatisfy { $0["observed_at"]?.stringValue != nil })
    }

    @Test("Signed out is a warning that says to run codex login; Codex stays ready")
    func codexAccountSignedOut() async throws {
        let ledger = CodexUsageLedger()
        // A window an earlier sign-in reported.
        ledger.record([AgentRuntimeRateLimit(window: "five_hour", status: .allowed, usedPercent: 10)], at: Date())
        let status = await AgentRuntimeStatusService(
            host: host(bundle: .success(Self.codexBundle), codex: "/opt/codex"), codexUsage: ledger, log: { _ in })
            .statusWithAccount()
        #expect(status.ready(for: .codex))
        #expect(status.codexAccount?.state == .signedOut)
        #expect(status.warnings == [CodexAccountStatus.signedOutWarning])
        #expect(status.warnings.first?.contains("`codex login`") == true)
        #expect(status.problems(for: .codex).isEmpty)
        // Signed out there is no plan, so nothing seen before still shows.
        #expect(ledger.snapshot().isEmpty)
        let payload = try #require(status.json(codexUsage: ledger.snapshot())["codex_account"]?.objectValue)
        #expect(payload["state"] == .string("signed_out"))
        #expect(payload["usage"] == .array([]))
    }

    @Test("An API key has no plan windows; a probe that fails or says nothing is a warning, and keeps what was seen")
    func codexAccountApiKeyAndFailures() async throws {
        let ledger = CodexUsageLedger()
        let keyed = await AgentRuntimeStatusService(
            host: host(bundle: .success(Self.codexBundle), codex: "/opt/codex", account: Self.apiKey),
            codexUsage: ledger, log: { _ in }).statusWithAccount()
        #expect(keyed.codexAccount?.state == .signedIn && keyed.codexAccount?.method == "apiKey")
        #expect(keyed.codexAccount?.hasPlanWindows == false)
        #expect(keyed.warnings.isEmpty)

        ledger.record([AgentRuntimeRateLimit(window: "five_hour", status: .allowed, usedPercent: 10)], at: Date())
        for (answer, expected) in [
            (Self.refused, "spawn ENOENT"), ("", "didn't answer"), ("Error: Cannot find module\n", "didn't answer"),
        ] {
            let status = await AgentRuntimeStatusService(
                host: host(bundle: .success(Self.codexBundle), codex: "/opt/codex", account: answer),
                codexUsage: ledger, log: { _ in }).statusWithAccount()
            #expect(status.ready(for: .codex))
            let account = try #require(status.codexAccount)
            #expect(account.state == nil)
            #expect(account.problem?.contains(expected) == true, "\(account.problem ?? "nil")")
            #expect(status.warnings.count == 1)
            #expect(status.warnings.first?.hasPrefix("Crow couldn't ask Codex whether it's signed in") == true)
            let payload = try #require(status.json["codex_account"]?.objectValue)
            #expect(payload["state"] == .null && payload["problem"] != .null)
        }
        // A failed ask isn't a sign-out: the window seen before stays.
        #expect(ledger.snapshot().count == 1)
    }

    @Test("No Codex, a Codex below the floor, or a runner that can't start Codex: no sign-in probe")
    func codexAccountNotAsked() async throws {
        for host in [
            host(bundle: .success(Self.codexBundle), account: Self.signedIn),
            host(bundle: .success(Self.codexBundle), codex: "/opt/codex", codexVersion: "codex-cli 0.160.0\n"),
            host(codex: "/opt/codex", account: Self.signedIn),
        ] {
            let calls = Calls()
            var counted = host
            let probe = host.probeCodexAccount
            counted.probeCodexAccount = { node, runner, codex, timeout in
                calls.add("probe")
                return await probe(node, runner, codex, timeout)
            }
            let status = await AgentRuntimeStatusService(host: counted, log: { _ in }).statusWithAccount()
            #expect(calls.runs.isEmpty)
            #expect(status.codexAccount == nil)
            #expect(status.json["codex_account"] == .null)
        }
    }

    /// crow#1875 review: a session's start asks `status()`, which must not
    /// wait on Codex's sign-in (an app-server start and a network read).
    @Test("A session's start never waits on Codex's sign-in; agent-runtime-status does, and the answer carries over")
    func codexAccountOffTheCheckPath() async throws {
        let probeGate = Gate()
        let calls = Calls()
        let service = AgentRuntimeStatusService(
            host: host(
                bundle: .success(Self.codexBundle), codex: "/opt/codex", account: Self.signedIn, calls: calls,
                probeGate: probeGate),
            log: { _ in })
        // The probe is held, and the check answers anyway (as `liveTools`,
        // which asks `status()`, gets it): both harnesses can start.
        let status = await service.status()
        #expect(status.ready(for: .claude) && status.ready(for: .codex))
        #expect(status.codexAccount == nil)
        // agent-runtime-status waits for the probe that check started.
        let rpc = Task { await service.statusWithAccount() }
        for _ in 0..<1000 where !calls.runs.contains(where: { $0.hasPrefix("probe ") }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        await probeGate.release()
        #expect(await rpc.value.codexAccount?.state == .signedIn)
        // A recheck starts at once with the last answer, until its own probe answers.
        let again = await service.status(refresh: true)
        #expect(again.codexAccount?.state == .signedIn)
        #expect(await service.statusWithAccount().codexAccount?.state == .signedIn)
        #expect(calls.runs.filter { $0.hasPrefix("probe ") }.count == 2)
    }

    @Test("agent-runtime-status carries the windows Codex sessions reported since the check")
    func codexAccountRPCUsage() async throws {
        let ledger = CodexUsageLedger()
        let service = AgentRuntimeStatusService(
            host: host(bundle: .success(Self.codexBundle), codex: "/opt/codex", account: Self.signedIn),
            codexUsage: ledger, log: { _ in })
        _ = await service.statusWithAccount()
        // A Codex session's usage.updated, as the supervisor records it.
        ledger.record([AgentRuntimeRateLimit(window: "five_hour", status: .rejected, usedPercent: 100)], at: Date())
        let appState = await MainActor.run { AppState() }
        let router = CommandRouter(handlers: makeAgentRuntimeHandlers(
            status: service, appState: appState, agentRuntime: nil))
        let reply = await router.handle(request: JSONRPCRequest(id: 1, method: "agent-runtime-status", params: [:]))
        let payload = try #require(reply.result?["codex_account"]?.objectValue)
        let usage = try #require(payload["usage"]?.arrayValue).compactMap(\.objectValue)
        #expect(usage.map { $0["window"] } == [.string("five_hour"), .string("seven_day")])
        #expect(usage.first?["status"] == .string("rejected") && usage.first?["used_percent"] == .double(100))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(JSONValue.object(reply.result ?? [:])), as: UTF8.self)
        #expect(!text.contains("/opt/") && !text.contains("@"))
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
        #expect(json["harnesses"] == .object(["claude": .bool(true), "codex": .bool(false), "opencode": .bool(false), "grok": .bool(false), "antigravity": .bool(false)]))
        // Asked only of a Codex the runtime can start (crow#1875).
        #expect(json["codex_account"] == .null)
        // Nor of an OpenCode (crow#2037).
        #expect(json["opencode_account"] == .null && bundle["opencode_min"] == .null)
        for key in ["node", "claude", "codex", "opencode"] {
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
