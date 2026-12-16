import Foundation

/// A `major.minor.patch` version as `node --version`, `claude --version` and the
/// Agent SDK runtime's `versions.json` report it.
///
/// Parsing is deliberately narrow: a leading `v` is dropped, the first three
/// dot-separated fields must start with digits, and anything after the patch's
/// digits (`-rc.1`, ` (Claude Code)`) is ignored. A pre-release compares equal
/// to its release, which is the safe direction for a floor check (`22.0.0-rc.1`
/// passes an `18.14.0` floor; nobody ships `18.14.0-rc` as Node).
public struct AgentRuntimeVersion: Comparable, Sendable, Hashable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// `"18.14.0"`, `"v22.11.0"`, `"2.1.332"`; nil for anything else.
    public init?(_ text: String) {
        var s = Substring(text.trimmingCharacters(in: .whitespaces))
        if s.first == "v" { s = s.dropFirst() }
        let fields = s.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count == 3 else { return nil }
        // The patch may carry a pre-release or build suffix (`0-rc.1`, `0+b`).
        let patchDigits = fields[2].prefix(while: Self.isDigit)
        let suffix = fields[2].dropFirst(patchDigits.count)
        guard Self.isNumber(fields[0]), Self.isNumber(fields[1]), Self.isNumber(patchDigits),
              suffix.isEmpty || suffix.first == "-" || suffix.first == "+",
              let major = Int(fields[0]), let minor = Int(fields[1]), let patch = Int(patchDigits)
        else { return nil }
        self.init(major: major, minor: minor, patch: patch)
    }

    private static func isDigit(_ c: Character) -> Bool { c.isASCII && c.isNumber }
    private static func isNumber(_ s: Substring) -> Bool { !s.isEmpty && s.count <= 9 && s.allSatisfy(isDigit) }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (a: Self, b: Self) -> Bool {
        (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
    }
}

/// One host requirement of the Agent SDK runtime (`node` or `claude`), as the
/// startup check found it. Never carries a path: `agent-runtime-status` reports
/// what was found, not where, like `agents list` (crow#1615).
public struct AgentRuntimeComponentStatus: Sendable, Equatable {
    /// The binary resolved.
    public var found: Bool
    /// The version it reported (`v22.11.0`, `2.1.332`), when it reported one.
    public var version: String?
    /// The runtime can use it. A `warning` does not clear this.
    public var ok: Bool
    /// Usable, but worth telling the operator (an older Claude Code).
    public var warning: String?
    /// Why `ok` is false.
    public var problem: String?

    public init(found: Bool, version: String? = nil, ok: Bool, warning: String? = nil, problem: String? = nil) {
        self.found = found
        self.version = version
        self.ok = ok
        self.warning = warning
        self.problem = problem
    }
}

/// The bundle half of the runtime status: whether crowd shipped with a usable
/// `agent-runtime.mjs` and what its `versions.json` says.
public struct AgentRuntimeBundleStatus: Sendable, Equatable {
    public var present: Bool
    public var protocolVersion: Int?
    public var sdkVersion: String?
    public var claudeCodeVersion: String?
    public var nodeMin: String?
    /// Why the bundle can't be used ("bundle missing", a protocol mismatch).
    public var problem: String?

    public init(
        present: Bool, protocolVersion: Int? = nil, sdkVersion: String? = nil,
        claudeCodeVersion: String? = nil, nodeMin: String? = nil, problem: String? = nil
    ) {
        self.present = present
        self.protocolVersion = protocolVersion
        self.sdkVersion = sdkVersion
        self.claudeCodeVersion = claudeCodeVersion
        self.nodeMin = nodeMin
        self.problem = problem
    }
}

/// Whether this host can run the Agent SDK runtime: the bundle, Node and
/// Claude Code (crow#1615). `crow agents runtime-status` and Settings → About
/// show it.
public struct AgentRuntimeStatus: Sendable, Equatable {
    public var bundle: AgentRuntimeBundleStatus
    public var node: AgentRuntimeComponentStatus
    public var claude: AgentRuntimeComponentStatus

    public init(bundle: AgentRuntimeBundleStatus, node: AgentRuntimeComponentStatus, claude: AgentRuntimeComponentStatus) {
        self.bundle = bundle
        self.node = node
        self.claude = claude
    }

    /// Every part usable. Warnings don't count against it.
    public var ready: Bool { bundle.present && bundle.problem == nil && node.ok && claude.ok }

    /// Every problem and warning, in bundle → node → claude order: the one
    /// startup log line, and the About page's "Not ready" text.
    public var problems: [String] {
        [bundle.problem, node.problem, claude.problem].compactMap { $0 }
    }

    public var warnings: [String] {
        [node.warning, claude.warning].compactMap { $0 }
    }
}

/// Pure helpers behind crowd's Agent SDK runtime host check (crow#1615): find
/// `node`, read `node --version` and `claude --version`, and judge them against
/// the bundle's `versions.json`. No process is run here; crowd runs the
/// binaries (bounded by `nodeTimeout` / `claudeTimeout`) and hands the output in.
public enum AgentRuntimeHost {
    /// Overrides the `node` the runtime runs with (also the chat spike's).
    public static let nodeEnvKey = "CROW_AGENT_SDK_NODE"

    /// The floor when there is no bundle to say otherwise: the SDK's own
    /// `engines.node`, and the bundle's esbuild target.
    public static let defaultNodeMinimum = AgentRuntimeVersion(major: 18, minor: 14, patch: 0)

    /// The oldest Claude Code the runtime can drive (crow#1759). The runner
    /// hands inline settings to Claude Code over stdin
    /// (`settingsDelivery: 'initialize'`), which 2.1.327 added; an older one
    /// exits at startup with an unknown-option error. The bundle's copy is
    /// `CLAUDE_CODE_MIN` in `agent-runtime/bridge.mjs`; a runtime test reads
    /// this line and keeps the two equal.
    public static let claudeMinimum = AgentRuntimeVersion(major: 2, minor: 1, patch: 327)

    /// `node --version` answers at once; 5 s only absorbs a loaded host.
    public static let nodeTimeout: Duration = .seconds(5)
    /// `claude --version` can take far longer than node: a native CLI's first
    /// start, or a slow filesystem, has been seen past a few seconds.
    public static let claudeTimeout: Duration = .seconds(20)

    /// The `node` the runtime would run: `CROW_AGENT_SDK_NODE`, else the first
    /// `node` on the login-shell PATH.
    public static func nodeBinary(env: [String: String], findExecutable: (String) -> String?) -> String? {
        if let pinned = env[nodeEnvKey]?.trimmingCharacters(in: .whitespaces), !pinned.isEmpty {
            return pinned
        }
        return findExecutable("node")
    }

    /// The first line of `output` that starts with a version. `node --version`
    /// prints `v22.11.0`; `claude --version` prints `2.1.332 (Claude Code)`,
    /// possibly after a notice line.
    public static func parseVersion(_ output: String) -> AgentRuntimeVersion? {
        for line in output.split(whereSeparator: \.isNewline) {
            let token = line.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            if let v = AgentRuntimeVersion(token) { return v }
        }
        return nil
    }

    /// Judge `node`. `path` nil: not found. `output` nil or versionless: it ran
    /// but said nothing usable (timed out, crashed, or isn't Node).
    public static func checkNode(
        path: String?, output: String?, minimum: AgentRuntimeVersion = defaultNodeMinimum
    ) -> AgentRuntimeComponentStatus {
        guard path != nil else {
            return .init(found: false, ok: false, problem:
                "Node.js was not found on the login-shell PATH. Install Node \(minimum) or newer, or set \(nodeEnvKey).")
        }
        guard let output, let version = parseVersion(output) else {
            return .init(found: true, ok: false, problem:
                "`node --version` reported no version within \(seconds(nodeTimeout)) s.")
        }
        let shown = "v\(version)"
        guard version >= minimum else {
            return .init(found: true, version: shown, ok: false, problem:
                "Node \(shown) is older than \(minimum), the oldest the Agent SDK runtime runs on.")
        }
        return .init(found: true, version: shown, ok: true)
    }

    /// Judge `claude`. Older than `minimum` (``claudeMinimum``) is a problem:
    /// the runner's query can't start on it. Older than `expected` (the Claude
    /// Code version the SDK is built against) is only a warning: the CLI's
    /// stream protocol is versioned loosely, and an operator a few releases
    /// behind should still get a session.
    public static func checkClaude(
        path: String?, output: String?, expected: AgentRuntimeVersion?,
        minimum: AgentRuntimeVersion = claudeMinimum
    ) -> AgentRuntimeComponentStatus {
        guard path != nil else {
            return .init(found: false, ok: false, problem:
                "Claude Code (`claude`) was not found. Install it, or point defaults.binaries at it.")
        }
        guard let output, let version = parseVersion(output) else {
            return .init(found: true, ok: false, problem:
                "`claude --version` reported no version within \(seconds(claudeTimeout)) s.")
        }
        let shown = version.description
        guard version >= minimum else {
            return .init(found: true, version: shown, ok: false, problem:
                "Claude Code \(shown) is older than \(minimum), the oldest the Agent SDK runtime can start. Update Claude Code.")
        }
        if let expected, version < expected {
            return .init(found: true, version: shown, ok: true, warning:
                "Claude Code \(shown) is older than \(expected), the version this Agent SDK is built against. Update it if SDK sessions misbehave.")
        }
        return .init(found: true, version: shown, ok: true)
    }

    private static func seconds(_ d: Duration) -> Int64 { d.components.seconds }
}
