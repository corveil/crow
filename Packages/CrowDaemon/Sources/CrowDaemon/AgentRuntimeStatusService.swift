import CrowClaude
import CrowCodex
import CrowCore
import CrowIPC
import Foundation

/// crowd's Agent SDK runtime host check (crow#1615): is the bundle there, and
/// do this host's `node`, `claude` and `codex` (crow#1872) run it?
///
/// Runs once off the startup path, again when `configReloaded` fires, and on
/// `agent-runtime-status` with `refresh: true`; otherwise answers from the
/// cache. Concurrent asks share one check. It never blocks or fails crowd's
/// startup, and logs one line per distinct result.
actor AgentRuntimeStatusService {
    /// Runs `<binary> <arg>` and returns its output, or "" on failure or timeout.
    typealias Runner = @Sendable (_ binary: String, _ arg: String, _ timeout: Duration) async -> String

    /// What the check reads from the host. Injected so tests never run a process.
    struct Host: Sendable {
        var loadBundle: @Sendable () -> Result<AgentRuntimeBundle, AgentRuntimeBundle.LoadError>
        /// The `node` the runtime would run (`CROW_AGENT_SDK_NODE`, else PATH).
        var findNode: @Sendable () -> String?
        /// The `claude` it would pass as `--claude` (the Claude agent's
        /// `launchBinary()`, so `defaults.binaries` applies).
        var findClaude: @Sendable () -> String?
        /// The `codex` a Codex runner would start (the Codex agent's
        /// `launchBinary()`, so `defaults.binaries` applies), crow#1872.
        var findCodex: @Sendable () -> String? = { nil }
        var run: Runner

        static let live = Host(
            loadBundle: { AgentRuntimeBundle.load() },
            findNode: { liveNode() },
            findClaude: { ClaudeCodeAgent().launchBinary() },
            findCodex: { OpenAICodexAgent().launchBinary() },
            run: { binary, arg, timeout in
                let c = timeout.components
                let nanos = UInt64(c.seconds) * 1_000_000_000 + UInt64(c.attoseconds / 1_000_000_000)
                return await BinaryIdentityProbe.run(binary, arg, runner: ProcessShellRunner(), timeoutNanos: nanos)
            })

        /// The same lookup the runner's launch uses, so the check judges the `node` it runs.
        static func liveNode() -> String? {
            guard let path = AgentRuntimeHost.nodeBinary(
                env: ProcessInfo.processInfo.environment,
                findExecutable: { ShellEnvironment.shared.findExecutable($0) }) else { return nil }
            return FileManager.default.isExecutableFile(atPath: path) ? path : nil
        }
    }

    private let host: Host
    private let log: @Sendable (String) -> Void
    private var cached: AgentRuntimeStatus?
    private var inFlight: Task<AgentRuntimeStatus, Never>?
    private var lastLogged: String?
    /// Asks that joined a check already running (tests observe the coalescing).
    private(set) var joinedChecks = 0

    init(host: Host = .live, log: @escaping @Sendable (String) -> Void) {
        self.host = host
        self.log = log
    }

    /// The cached result, or a fresh check when there is none yet or `refresh`
    /// asks for one. A check already running is joined, not repeated.
    func status(refresh: Bool = false) async -> AgentRuntimeStatus {
        if let inFlight {
            joinedChecks += 1
            return await inFlight.value
        }
        if !refresh, let cached { return cached }
        let host = self.host
        let task = Task { await Self.check(host) }
        inFlight = task
        let result = await task.value
        inFlight = nil
        cached = result
        report(result)
        return result
    }

    /// Start a check without waiting for it (startup, `configReloaded`).
    nonisolated func refreshInBackground() {
        Task { _ = await self.status(refresh: true) }
    }

    static func check(_ host: Host) async -> AgentRuntimeStatus {
        let loaded = host.loadBundle()
        let bundle = AgentRuntimeBundle.status(loaded)
        let versions = try? loaded.get().versions
        let nodeMin = versions.flatMap { AgentRuntimeVersion($0.nodeMin) } ?? AgentRuntimeHost.defaultNodeMinimum
        let expectedClaude = versions.flatMap { AgentRuntimeVersion($0.claudeCodeVersion) }
        let codexMin = versions?.codexFloor ?? AgentRuntimeHost.codexMinimum

        let nodePath = host.findNode()
        let claudePath = host.findClaude()
        let codexPath = host.findCodex()
        async let nodeOut = version(nodePath, host, AgentRuntimeHost.nodeTimeout)
        async let claudeOut = version(claudePath, host, AgentRuntimeHost.claudeTimeout)
        async let codexOut = version(codexPath, host, AgentRuntimeHost.codexTimeout)
        let node = AgentRuntimeHost.checkNode(path: nodePath, output: await nodeOut, minimum: nodeMin)
        let claude = AgentRuntimeHost.checkClaude(path: claudePath, output: await claudeOut, expected: expectedClaude)
        let codex = AgentRuntimeHost.checkCodex(path: codexPath, output: await codexOut, minimum: codexMin)
        return AgentRuntimeStatus(bundle: bundle, node: node, claude: claude, codex: codex)
    }

    private static func version(_ path: String?, _ host: Host, _ timeout: Duration) async -> String? {
        guard let path else { return nil }
        return await host.run(path, "--version", timeout)
    }

    /// One line per distinct result: a recheck that finds the same thing stays
    /// quiet. Versions and problem text only, never a path or an env value.
    private func report(_ status: AgentRuntimeStatus) {
        let line = Self.logLine(status)
        guard line != lastLogged else { return }
        lastLogged = line
        log(line)
    }

    static func logLine(_ status: AgentRuntimeStatus) -> String {
        let warnings = status.warnings.isEmpty ? "" : " Warning: " + status.warnings.joined(separator: " ")
        guard status.ready else {
            return "WARNING: Agent SDK runtime not ready: " + status.problems.joined(separator: " ") + warnings
        }
        let codex = status.codex.ok ? ", Codex \(status.codex.version ?? "?")" : ""
        return "Agent SDK runtime ready: protocol \(status.bundle.protocolVersion ?? 0), "
            + "SDK \(status.bundle.sdkVersion ?? "?"), Node \(status.node.version ?? "?"), "
            + "Claude Code \(status.claude.ok ? status.claude.version ?? "?" : "not ready")\(codex)." + warnings
    }
}

extension AgentRuntimeStatus {
    /// The `agent-runtime-status` payload. No absolute paths, like `agents list`.
    var json: [String: JSONValue] {
        func str(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
        func component(_ c: AgentRuntimeComponentStatus) -> JSONValue {
            .object([
                "found": .bool(c.found), "version": str(c.version), "ok": .bool(c.ok),
                "warning": str(c.warning), "problem": str(c.problem),
            ])
        }
        return [
            "bundle": .object([
                "present": .bool(bundle.present),
                "protocol": bundle.protocolVersion.map { .int($0) } ?? .null,
                "sdk_version": str(bundle.sdkVersion),
                "claude_code_version": str(bundle.claudeCodeVersion),
                "node_min": str(bundle.nodeMin),
                "codex_min": str(bundle.codexMin),
                // What the bundle's runner starts (crow#1872); null from a
                // bundle built before it, whose runner starts claude only.
                "harnesses": bundle.harnesses.map { .array($0.map { .string($0) }) } ?? .null,
                "problem": str(bundle.problem),
            ]),
            "node": component(node),
            "claude": component(claude),
            "codex": component(codex),
            "ready": .bool(ready),
            // Which harnesses this host can start (crow#1872): the binary
            // passes and the bundle's runner starts it. The runner a start
            // spawns says so again in its welcome.
            "harnesses": .object([
                AgentRuntimeHarness.claude.rawValue: .bool(ready(for: .claude)),
                AgentRuntimeHarness.codex.rawValue: .bool(ready(for: .codex)),
            ]),
        ]
    }
}
