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

    init(protocolVersion: Int, sdkVersion: String, claudeCodeVersion: String, nodeMin: String, runnerProtocol: Int? = nil) {
        self.protocolVersion = protocolVersion
        self.sdkVersion = sdkVersion
        self.claudeCodeVersion = claudeCodeVersion
        self.nodeMin = nodeMin
        self.runnerProtocol = runnerProtocol
    }

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case sdkVersion = "sdk_version"
        case claudeCodeVersion = "claude_code_version"
        case nodeMin = "node_min"
        case runnerProtocol = "runner_protocol"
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
                claudeCodeVersion: v.claudeCodeVersion, nodeMin: v.nodeMin, problem: bundle.problem)
        case .failure(let error):
            return AgentRuntimeBundleStatus(present: false, problem: error.description)
        }
    }
}

/// The sidecar's first stdout line (crow#1615):
/// `{"type":"hello","protocol":1,"sdk_version":"…","node_version":"v…"}`.
/// crowd reads it before it sends any command, and refuses (and kills) a
/// sidecar that doesn't say hello or speaks another protocol.
enum AgentRuntimeHandshake {
    struct Hello: Sendable, Equatable {
        var protocolVersion: Int
        var sdkVersion: String?
        var nodeVersion: String?
    }

    enum Outcome: Sendable, Equatable {
        case accepted(Hello)
        case refused(String)
    }

    /// How long crowd waits for the hello. Node starts and parses the bundle
    /// in well under a second; this only absorbs a loaded host.
    static let timeout: Duration = .seconds(15)

    /// Judge the first line. The refusal text never quotes the line: it is
    /// whatever the process printed.
    static func check(firstLine line: String, expectedProtocol: Int) -> Outcome {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "hello" else {
            return .refused("The Agent SDK runtime didn't start with a hello line; it is not a sidecar this crowd can run.")
        }
        guard let proto = object["protocol"] as? Int else {
            return .refused("The Agent SDK runtime's hello names no protocol.")
        }
        guard proto == expectedProtocol else {
            return .refused("The Agent SDK runtime speaks protocol \(proto); crowd expects \(expectedProtocol).")
        }
        return .accepted(Hello(
            protocolVersion: proto,
            sdkVersion: object["sdk_version"] as? String,
            nodeVersion: object["node_version"] as? String))
    }
}
