import CrowCore
import CrowIPC
import CrowEngine
import Foundation
import Testing

@testable import CrowDaemon

/// The Agent SDK runtime bundle crowd ships, and the sidecar handshake
/// (crow#1615). Fixtures and fakes only: no node, no network (ADR 0012).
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
    }

    // MARK: - Handshake

    @Test("hello is accepted at the expected protocol, refused otherwise")
    func handshakeCheck() {
        let hello = #"{"type":"hello","protocol":1,"sdk_version":"0.3.332","node_version":"v22.11.0"}"#
        #expect(AgentRuntimeHandshake.check(firstLine: hello, expectedProtocol: 1)
            == .accepted(.init(protocolVersion: 1, sdkVersion: "0.3.332", nodeVersion: "v22.11.0")))

        guard case .refused(let why) = AgentRuntimeHandshake.check(firstLine: hello, expectedProtocol: 2) else {
            Issue.record("a protocol mismatch was accepted"); return
        }
        #expect(why.contains("protocol 1") && why.contains("expects 2"))

        for line in ["not json", #"{"kind":"ready"}"#, #"{"type":"hello"}"#, #"{"type":"hello","protocol":"1"}"#, "[]"] {
            guard case .refused(let why) = AgentRuntimeHandshake.check(firstLine: line, expectedProtocol: 1) else {
                Issue.record("accepted \(line)"); continue
            }
            // The refusal never quotes what the process printed.
            #expect(!why.contains(line))
        }
    }

    // MARK: - The spike reads the hello first

    private func spike(firstLine: String?, helloTimeout: Duration = .seconds(5))
        -> (AgentSDKSpike, AgentSDKSpikeTests.Launches)
    {
        let launches = AgentSDKSpikeTests.Launches(firstLine: firstLine)
        let spike = AgentSDKSpike(
            config: AgentSDKSpikeTests.config, launcher: launches.launcher, push: { _ in },
            helloTimeout: helloTimeout)
        return (spike, launches)
    }

    private func message(_ spike: AgentSDKSpike, _ session: UUID) async -> AgentSDKSpikeError? {
        do {
            try await spike.input(session: session, cwd: "/w", command: ["op": .string("message"), "text": .string("hi")])
            return nil
        } catch let error as AgentSDKSpikeError {
            return error
        } catch {
            Issue.record("unexpected \(error)")
            return nil
        }
    }

    @Test("A hello with a protocol mismatch is refused: the sidecar is killed and sent nothing")
    func spikeRefusesMismatch() async throws {
        let (spike, launches) = spike(firstLine: #"{"type":"hello","protocol":2,"sdk_version":"9.9.9","node_version":"v22.0.0"}"#)
        let session = UUID()
        let error = await message(spike, session)
        guard case .refused(let why)? = error else { Issue.record("not refused: \(String(describing: error))"); return }
        #expect(why.contains("protocol 2"))

        let fake = try #require(launches.last)
        #expect(fake.killed)
        #expect(fake.sent.isEmpty)
        let page = await spike.page(session: session, after: nil)
        #expect(!page.running)
        let notice = page.events.last?.objectValue
        #expect(notice?["kind"] == .string("notice") && notice?["is_error"] == .bool(true))
        #expect(notice?["text"]?.stringValue?.contains("protocol 2") == true)

        // Anything the refused sidecar still prints lands nowhere.
        fake.say(#"{"kind":"assistant","text":"late"}"#)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await spike.page(session: session, after: nil).events.count == page.events.count)
        // And the next message starts a fresh sidecar.
        _ = await message(spike, session)
        #expect(launches.all.count == 2)
    }

    @Test("A hello at the expected protocol is not a chat event, and the message follows it")
    func spikeAcceptsHello() async throws {
        let (spike, launches) = spike(firstLine: AgentSDKSpikeTests.hello)
        let session = UUID()
        #expect(await message(spike, session) == nil)
        let fake = try #require(launches.last)
        #expect(!fake.killed)
        #expect(fake.sent == [["op": .string("message"), "text": .string("hi")]])
        let page = await spike.page(session: session, after: nil)
        #expect(page.running && page.events.isEmpty)
    }

    @Test("A sidecar that stays silent, or prints something else first, is refused")
    func spikeRefusesSilenceAndNonsense() async throws {
        let (silent, silentLaunches) = spike(firstLine: nil, helloTimeout: .milliseconds(100))
        guard case .refused(let why)? = await message(silent, UUID()) else { Issue.record("silence accepted"); return }
        #expect(why.contains("hello"))
        #expect(silentLaunches.last?.killed == true)

        let (chatty, chattyLaunches) = spike(firstLine: #"{"kind":"ready"}"#)
        guard case .refused? = await message(chatty, UUID()) else { Issue.record("no hello accepted"); return }
        #expect(chattyLaunches.last?.killed == true)
    }

    @Test("A session closed while its sidecar starts stops waiting for the hello")
    func spikeEndedDuringHandshake() async throws {
        let (spike, launches) = spike(firstLine: nil, helloTimeout: .seconds(30))
        let session = UUID()
        let started = ContinuousClock.now
        async let error = message(spike, session)
        for _ in 0..<500 where launches.last == nil { try await Task.sleep(for: .milliseconds(2)) }
        await spike.prune(running: [], existing: [session])
        #expect(await error == .notRunning)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(launches.last?.stopped == true)
        let page = await spike.page(session: session, after: nil)
        #expect(!page.running)
        #expect(page.events.allSatisfy { $0.objectValue?["is_error"] != .bool(true) })
    }

    @Test("A sidecar that exits before its hello is refused")
    func spikeRefusesEarlyExit() async throws {
        let (spike, launches) = spike(firstLine: nil)
        let session = UUID()
        async let error = message(spike, session)
        // Let the start reach its wait, then exit.
        for _ in 0..<200 where launches.last == nil { try await Task.sleep(for: .milliseconds(2)) }
        launches.last?.exit(2)
        guard case .refused(let why)? = await error else { Issue.record("exit accepted"); return }
        #expect(why.contains("status 2"))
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

    private func host(
        bundle: Result<AgentRuntimeBundle, AgentRuntimeBundle.LoadError> = .success(bundle),
        node: String? = "/usr/local/bin/node", nodeVersion: String = "v22.11.0\n",
        claude: String? = "/Users/op/.local/bin/claude", claudeVersion: String = "2.1.332 (Claude Code)\n",
        calls: Calls = Calls(), gate: Gate? = nil
    ) -> AgentRuntimeStatusService.Host {
        AgentRuntimeStatusService.Host(
            loadBundle: { bundle },
            findNode: { node },
            findClaude: { claude },
            run: { binary, arg, timeout in
                calls.add("\((binary as NSString).lastPathComponent) \(arg) \(timeout.components.seconds)")
                await gate?.wait()
                return (binary as NSString).lastPathComponent == "node" ? nodeVersion : claudeVersion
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

    @Test("An older Claude Code warns but stays ready; a missing bundle is not ready")
    func warningsAndBundle() async {
        let older = await AgentRuntimeStatusService(host: host(claudeVersion: "2.1.300 (Claude Code)"), log: { _ in }).status()
        #expect(older.ready && older.claude.warning?.contains("2.1.300") == true)

        let missing = await AgentRuntimeStatusService(host: host(bundle: .failure(.missing)), log: { _ in }).status()
        #expect(!missing.ready && !missing.bundle.present)
        // Without versions.json there's no Claude Code version to warn against.
        #expect(missing.claude.warning == nil)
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
        for key in ["node", "claude"] {
            let c = try #require(json[key]?.objectValue)
            #expect(Set(c.keys) == ["found", "version", "ok", "warning", "problem"])
        }
        let text = AgentSDKSpike.encode(.object(json))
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
