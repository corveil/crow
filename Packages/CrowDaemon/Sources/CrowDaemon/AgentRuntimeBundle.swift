import CrowCore
import Foundation

/// `versions.json`, written beside the bundle by `scripts/build-agent-runtime.sh`.
struct AgentRuntimeVersions: Codable, Sendable, Equatable {
    /// The stdio protocol the bundled sidecar speaks (its `PROTOCOL_VERSION`).
    var protocolVersion: Int
    /// The Claude Agent SDK version in the bundle.
    var sdkVersion: String
    /// The Claude Code version that SDK is built against.
    var claudeCodeVersion: String
    /// The oldest Node the bundle runs on (its esbuild target).
    var nodeMin: String
    /// The socket protocol its detached runner (`agent-runner.mjs`, crow#1618)
    /// speaks. Nil in a bundle built before the runner existed.
    var runnerProtocol: Int?
    /// The oldest Codex its app-server client accepts (`CODEX_VERSION_FLOOR`
    /// in `codex-app-server.mjs`, crow#1872). Nil in a bundle built before it.
    var codexMin: String?
    /// The oldest OpenCode its runner drives (`OPENCODE_VERSION_FLOOR` in
    /// `opencode-server.mjs`, crow#2037). Nil in a bundle built before it.
    var opencodeMin: String?
    /// The oldest Grok Build of each major its runner drives
    /// (`GROK_VERSION_FLOORS` in `grok-versions.mjs`, crow#2042). Nil in a
    /// bundle built before it.
    var grokMin: [String]?
    /// The oldest Antigravity its runner drives (`ANTIGRAVITY_VERSION_FLOOR` in
    /// `antigravity-versions.mjs`, crow#2044). Nil in a bundle built before it.
    var antigravityMin: String?
    /// The harnesses its runner starts, as `agent-runner.mjs --check` lists
    /// them (crow#1872). Nil in a bundle built before it: Claude only.
    var harnesses: [String]?

    init(
        protocolVersion: Int, sdkVersion: String, claudeCodeVersion: String, nodeMin: String,
        runnerProtocol: Int? = nil, codexMin: String? = nil, opencodeMin: String? = nil,
        grokMin: [String]? = nil, antigravityMin: String? = nil, harnesses: [String]? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.sdkVersion = sdkVersion
        self.claudeCodeVersion = claudeCodeVersion
        self.nodeMin = nodeMin
        self.runnerProtocol = runnerProtocol
        self.codexMin = codexMin
        self.opencodeMin = opencodeMin
        self.grokMin = grokMin
        self.antigravityMin = antigravityMin
        self.harnesses = harnesses
    }

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case sdkVersion = "sdk_version"
        case claudeCodeVersion = "claude_code_version"
        case nodeMin = "node_min"
        case runnerProtocol = "runner_protocol"
        case codexMin = "codex_min"
        case opencodeMin = "opencode_min"
        case grokMin = "grok_min"
        case antigravityMin = "antigravity_min"
        case harnesses
    }

    /// The oldest Codex the host check accepts: ADR 0042's floor
    /// (`AgentRuntimeHost.codexMinimum`), or the bundle's client floor when
    /// that is higher, so the check never passes a Codex the client refuses.
    var codexFloor: AgentRuntimeVersion {
        guard let raw = codexMin, let bundled = AgentRuntimeVersion(raw),
              bundled > AgentRuntimeHost.codexMinimum else { return AgentRuntimeHost.codexMinimum }
        return bundled
    }

    /// The oldest OpenCode the host check accepts: crowd's own floor, or the
    /// bundle's when that is higher, as ``codexFloor``.
    var opencodeFloor: AgentRuntimeVersion {
        guard let raw = opencodeMin, let bundled = AgentRuntimeVersion(raw),
              bundled > AgentRuntimeHost.opencodeMinimum else { return AgentRuntimeHost.opencodeMinimum }
        return bundled
    }

    /// The oldest Antigravity the host check accepts, as ``opencodeFloor``.
    var antigravityFloor: AgentRuntimeVersion {
        guard let raw = antigravityMin, let bundled = AgentRuntimeVersion(raw),
              bundled > AgentRuntimeHost.antigravityMinimum else { return AgentRuntimeHost.antigravityMinimum }
        return bundled
    }

    /// The oldest Grok Build of each major the host check accepts: crowd's own
    /// floors, each raised to the bundle's for that major when it is higher.
    var grokFloors: [AgentRuntimeVersion] {
        let bundled = (grokMin ?? []).compactMap { AgentRuntimeVersion($0) }
        return AgentRuntimeHost.grokMinimums.map { floor in
            ([floor] + bundled.filter { $0.major == floor.major }).max() ?? floor
        }
    }
}

/// The Agent SDK runtime crowd ships (crow#1615): the sidecar and the SDK
/// bundled into one `agent-runtime.mjs`, with its `versions.json`, in crowd's
/// resources under `agent-runtime/`. A crowd built without npm has only the
/// folder's README there, and reports "bundle missing".
struct AgentRuntimeBundle: Sendable, Equatable {
    /// The protocol this crowd speaks: the runtime event contract's version
    /// (ADR 0035). A bundle or a sidecar that says otherwise is refused.
    /// The sidecar's `PROTOCOL_VERSION` in `agent-runtime/bridge.mjs` must
    /// match it; `AgentRuntimeBundleTests` checks that.
    static let protocolVersion = AgentRuntimeProtocol.version

    /// Development override, like `CROW_WEB_DIR`: a folder holding
    /// `agent-runtime.mjs` and `versions.json`.
    static let dirEnvKey = "CROW_AGENT_RUNTIME_DIR"
    static let subdirectory = "agent-runtime"
    static let scriptName = "agent-runtime.mjs"
    /// The detached runner's bundled entry point (crow#1618).
    static let runnerScriptName = "agent-runner.mjs"
    static let versionsName = "versions.json"

    var directory: URL
    var versions: AgentRuntimeVersions

    var script: URL { directory.appendingPathComponent(Self.scriptName) }
    var runnerScript: URL { directory.appendingPathComponent(Self.runnerScriptName) }

    enum LoadError: Error, Equatable, CustomStringConvertible {
        /// No folder, or no `agent-runtime.mjs` / `versions.json` in it.
        case missing
        /// `versions.json` is there but doesn't decode.
        case unreadableVersions

        var description: String {
            switch self {
            case .missing:
                "The Agent SDK runtime bundle is missing: this crowd was built without npm. "
                    + "Install Node 18.14 or newer and rebuild (make daemon)."
            case .unreadableVersions:
                "The Agent SDK runtime bundle's versions.json can't be read."
            }
        }
    }

    /// Why this bundle can't run with this crowd, or nil.
    var problem: String? {
        guard versions.protocolVersion != Self.protocolVersion else { return nil }
        return "The Agent SDK runtime bundle speaks protocol \(versions.protocolVersion); "
            + "this crowd speaks \(Self.protocolVersion)."
    }

    /// The folder crowd reads: `CROW_AGENT_RUNTIME_DIR` when set, else the
    /// copy in crowd's resource bundle.
    static func directory(
        env: [String: String],
        resources: () -> URL? = { Bundle.module.url(forResource: subdirectory, withExtension: nil) }
    ) -> URL? {
        if let dir = env[dirEnvKey]?.trimmingCharacters(in: .whitespaces), !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        return resources()
    }

    static func load(directory: URL?) -> Result<AgentRuntimeBundle, LoadError> {
        guard let directory else { return .failure(.missing) }
        let fm = FileManager.default
        let versionsURL = directory.appendingPathComponent(versionsName)
        guard fm.fileExists(atPath: directory.appendingPathComponent(scriptName).path),
              fm.fileExists(atPath: versionsURL.path) else { return .failure(.missing) }
        guard let data = try? Data(contentsOf: versionsURL),
              let versions = try? JSONDecoder().decode(AgentRuntimeVersions.self, from: data)
        else { return .failure(.unreadableVersions) }
        return .success(AgentRuntimeBundle(directory: directory, versions: versions))
    }

    static func load(env: [String: String] = ProcessInfo.processInfo.environment) -> Result<AgentRuntimeBundle, LoadError> {
        load(directory: directory(env: env))
    }

    /// The bundle half of `agent-runtime-status`.
    static func status(_ loaded: Result<AgentRuntimeBundle, LoadError>) -> AgentRuntimeBundleStatus {
        switch loaded {
        case .success(let bundle):
            let v = bundle.versions
            return AgentRuntimeBundleStatus(
                present: true, protocolVersion: v.protocolVersion, sdkVersion: v.sdkVersion,
                claudeCodeVersion: v.claudeCodeVersion, nodeMin: v.nodeMin, codexMin: v.codexMin,
                opencodeMin: v.opencodeMin, grokMin: v.grokMin, antigravityMin: v.antigravityMin,
                harnesses: v.harnesses, problem: bundle.problem)
        case .failure(let error):
            return AgentRuntimeBundleStatus(present: false, problem: error.description)
        }
    }
}
