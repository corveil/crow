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

/// One host requirement of the Agent SDK runtime (`node`, `claude`, `codex`,
/// `opencode`, `grok` or `agy`), as the startup check found it. Never carries a path: `agent-runtime-status` reports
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
    /// The oldest Codex the bundle's app-server client accepts
    /// (`CODEX_VERSION_FLOOR`, crow#1872). Nil from a bundle built before it.
    public var codexMin: String?
    /// The oldest OpenCode the bundle's runner drives
    /// (`OPENCODE_VERSION_FLOOR`, crow#2037). Nil from a bundle built before it.
    public var opencodeMin: String?
    /// The oldest Grok Build of each major the bundle's runner drives
    /// (`GROK_VERSION_FLOORS`, crow#2042). Nil from a bundle built before it.
    public var grokMin: [String]?
    /// The oldest Antigravity the bundle's runner drives
    /// (`ANTIGRAVITY_VERSION_FLOOR`, crow#2044). Nil from a bundle built before it.
    public var antigravityMin: String?
    /// The harnesses the bundle's runner starts, as its `--check` lists them
    /// (crow#1872). Nil from a bundle built before it, whose runner starts
    /// Claude only (``runs(_:)``).
    public var harnesses: [String]?
    /// Why the bundle can't be used ("bundle missing", a protocol mismatch).
    public var problem: String?

    public init(
        present: Bool, protocolVersion: Int? = nil, sdkVersion: String? = nil,
        claudeCodeVersion: String? = nil, nodeMin: String? = nil, codexMin: String? = nil,
        opencodeMin: String? = nil, grokMin: [String]? = nil, antigravityMin: String? = nil,
        harnesses: [String]? = nil, problem: String? = nil
    ) {
        self.present = present
        self.protocolVersion = protocolVersion
        self.sdkVersion = sdkVersion
        self.claudeCodeVersion = claudeCodeVersion
        self.nodeMin = nodeMin
        self.codexMin = codexMin
        self.opencodeMin = opencodeMin
        self.grokMin = grokMin
        self.antigravityMin = antigravityMin
        self.harnesses = harnesses
        self.problem = problem
    }

    /// The harnesses the bundle's runner starts: its list, or `claude` for a
    /// runner built before it named them.
    public var runnerHarnesses: [String] { AgentRuntimeHarness.runnerHarnesses(harnesses) }

    /// Whether the bundle's runner starts `harness`.
    public func runs(_ harness: AgentRuntimeHarness) -> Bool { runnerHarnesses.contains(harness.rawValue) }
}

extension AgentRuntimeHarness {
    /// What a runner that names no harnesses starts (one built before
    /// crow#1868 names none in its `welcome`, before crow#1872 none in
    /// `--check`): Claude only.
    public static let olderRunner: [String] = [AgentRuntimeHarness.claude.rawValue]

    /// A runner's harness list, or ``olderRunner`` when it names none.
    public static func runnerHarnesses(_ listed: [String]?) -> [String] { listed ?? olderRunner }

    /// Why a runner that starts `runs` can't start `harness` (crow#1872):
    /// the host check's problem, `new-session`'s refusal and the start's.
    public static func runnerRefusal(_ harness: AgentRuntimeHarness, runs: [String]) -> String {
        "This Crow's SDK runtime runner can't start \(harness.rawValue) "
            + "(it runs \(runs.isEmpty ? "none" : runs.joined(separator: ", ")))."
    }
}

/// Whether this host can run the Agent SDK runtime: the bundle, Node, and
/// the harnesses it starts, Claude Code (crow#1615), Codex (crow#1872),
/// OpenCode (crow#2037), Grok Build (crow#2042) and Antigravity (crow#2044).
/// `crow agents runtime-status` and Settings → Experimental show it.
public struct AgentRuntimeStatus: Sendable, Equatable {
    public var bundle: AgentRuntimeBundleStatus
    public var node: AgentRuntimeComponentStatus
    public var claude: AgentRuntimeComponentStatus
    /// The host's `codex` (crow#1872). Not found is no problem for a host
    /// that runs Claude Code only.
    public var codex: AgentRuntimeComponentStatus
    /// Codex's sign-in, from `account/read` (crow#1875). Nil when it wasn't
    /// asked: no Codex the runtime can start here.
    public var codexAccount: CodexAccountStatus?
    /// The host's `opencode` (crow#2037). Not found is no problem, as for `codex`.
    public var opencode: AgentRuntimeComponentStatus
    /// Whether Crow's OpenCode is signed in (crow#2037). Nil when it wasn't
    /// asked: no OpenCode the runtime can start here.
    public var opencodeAccount: OpencodeAccountStatus?
    /// The host's `grok` (crow#2042). Not found is no problem, as for `codex`.
    public var grok: AgentRuntimeComponentStatus
    /// Whether Grok Build is signed in (crow#2042). Nil when it wasn't asked:
    /// no Grok Build the runtime can start here.
    public var grokAccount: GrokAccountStatus?
    /// The host's `agy` (crow#2044). Not found is no problem, as for `codex`.
    public var antigravity: AgentRuntimeComponentStatus
    /// Whether Antigravity is signed in (crow#2044). Nil when it wasn't asked:
    /// no Antigravity the runtime can start here.
    public var antigravityAccount: AntigravityAccountStatus?

    public init(
        bundle: AgentRuntimeBundleStatus, node: AgentRuntimeComponentStatus, claude: AgentRuntimeComponentStatus,
        codex: AgentRuntimeComponentStatus = AgentRuntimeHost.checkCodex(path: nil, output: nil),
        codexAccount: CodexAccountStatus? = nil,
        opencode: AgentRuntimeComponentStatus = AgentRuntimeHost.checkOpencode(path: nil, output: nil),
        opencodeAccount: OpencodeAccountStatus? = nil,
        grok: AgentRuntimeComponentStatus = AgentRuntimeHost.checkGrok(path: nil, output: nil),
        grokAccount: GrokAccountStatus? = nil,
        antigravity: AgentRuntimeComponentStatus = AgentRuntimeHost.checkAntigravity(path: nil, output: nil),
        antigravityAccount: AntigravityAccountStatus? = nil
    ) {
        self.bundle = bundle
        self.node = node
        self.claude = claude
        self.codex = codex
        self.codexAccount = codexAccount
        self.opencode = opencode
        self.opencodeAccount = opencodeAccount
        self.grok = grok
        self.grokAccount = grokAccount
        self.antigravity = antigravity
        self.antigravityAccount = antigravityAccount
    }

    /// The bundle and Node: what every harness needs.
    private var baseReady: Bool { bundle.present && bundle.problem == nil && node.ok }

    /// The runtime runs at least one harness here: a host with Codex and no
    /// Claude Code runs Codex SDK sessions. Warnings don't count against it.
    public var ready: Bool { AgentRuntimeHarness.knownCases.contains { ready(for: $0) } }

    /// The runtime can start `harness` here (crow#1872): the host's binary
    /// passes, and the bundle's runner starts it. The runner a start spawns
    /// says so again in its `welcome`.
    public func ready(for harness: AgentRuntimeHarness) -> Bool {
        guard baseReady, let component = component(for: harness) else { return false }
        return component.ok && bundle.runs(harness)
    }

    /// Why `harness` can't start here, its binary's problem first, then the
    /// runner's; nil when nothing about the harness itself stops it.
    private func harnessProblem(_ harness: AgentRuntimeHarness) -> String? {
        guard let component = component(for: harness) else {
            return "The SDK runtime doesn't run \(harness.rawValue)."
        }
        if let problem = component.problem { return problem }
        guard bundle.present, !bundle.runs(harness) else { return nil }
        return AgentRuntimeHarness.runnerRefusal(harness, runs: bundle.runnerHarnesses)
    }

    /// `harness`'s part of the status, nil for one the runtime doesn't start.
    public func component(for harness: AgentRuntimeHarness) -> AgentRuntimeComponentStatus? {
        switch harness {
        case .claude: claude
        case .codex: codex
        case .opencode: opencode
        case .grok: grok
        case .antigravity: antigravity
        case .unknown: nil
        }
    }

    /// Why the runtime can't run at all, in bundle → node → harness order:
    /// the one startup log line, and the Settings page's "Not ready" text.
    /// A harness's problem is listed only while no harness can run, and one
    /// other than Claude Code's only when its binary was found: most hosts
    /// have none, and Claude Code's problem says what they need.
    public var problems: [String] {
        let none = !AgentRuntimeHarness.knownCases.contains { component(for: $0)?.ok == true && bundle.runs($0) }
        let harnesses = none ? [
            harnessProblem(.claude), codex.found ? harnessProblem(.codex) : nil,
            opencode.found ? harnessProblem(.opencode) : nil, grok.found ? harnessProblem(.grok) : nil,
            antigravity.found ? harnessProblem(.antigravity) : nil,
        ] : []
        return ([bundle.problem, node.problem] + harnesses).compactMap { $0 }
    }

    /// Why the runtime can't start `harness` here, in bundle → node →
    /// harness order: what a start's refusal says (crow#1872).
    public func problems(for harness: AgentRuntimeHarness) -> [String] {
        [bundle.problem, node.problem, harnessProblem(harness)].compactMap { $0 }
    }

    /// Warnings, and the problem of a harness that was found but can't run
    /// while another can (a Codex older than the floor beside a working
    /// Claude Code). A harness that isn't installed isn't worth a warning.
    /// A Codex that is signed out says to run `codex login` (crow#1875): a
    /// warning, not a problem, since its sessions still start and say so
    /// themselves, and a terminal Codex would be signed out too. A Crow
    /// OpenCode that is signed out names its own sign-in command (crow#2037),
    /// a signed-out Grok Build says to run `grok login` (crow#2042), and a
    /// signed-out Antigravity `agy login` (crow#2044).
    public var warnings: [String] {
        var out = [node.warning, claude.warning, codex.warning, opencode.warning, grok.warning, antigravity.warning].compactMap { $0 }
        if ready {
            for harness in AgentRuntimeHarness.knownCases where component(for: harness)?.found == true {
                if !ready(for: harness), let problem = harnessProblem(harness) { out.append(problem) }
            }
        }
        if ready(for: .codex), let warning = codexAccount?.warning { out.append(warning) }
        if ready(for: .opencode), let warning = opencodeAccount?.warning { out.append(warning) }
        if ready(for: .grok), let warning = grokAccount?.warning { out.append(warning) }
        if ready(for: .antigravity), let warning = antigravityAccount?.warning { out.append(warning) }
        return out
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

    /// The oldest Codex the runtime drives (ADR 0042, decision 2): from
    /// 0.171.0 compaction keeps `additionalContext`, and a resume validates
    /// the thread's saved provider. The bundle's client enforces its own
    /// `CODEX_VERSION_FLOOR` at `initialize`; the host check uses the higher
    /// of the two, and a runtime test keeps the client's at or below this.
    public static let codexMinimum = AgentRuntimeVersion(major: 0, minor: 171, patch: 0)

    /// The oldest OpenCode the runtime drives (crow#2036): what its runner was
    /// built and checked against. OpenCode 1 has another API. The host check
    /// uses the bundle's `OPENCODE_VERSION_FLOOR` when that is higher, and a
    /// runtime test keeps the two equal.
    public static let opencodeMinimum = AgentRuntimeVersion(major: 2, minor: 6, patch: 7)

    /// The oldest Grok Build of each major the runtime drives (crow#2042): the
    /// two the probe ran (crow#2040). 1.x and 2.x are separate engines behind
    /// one protocol, so one floor can't cover both. A bundle's own floors
    /// (`GROK_VERSION_FLOORS`) are used where they are higher, and a runtime
    /// test keeps the two lists equal.
    public static let grokMinimums = [
        AgentRuntimeVersion(major: 1, minor: 0, patch: 122), AgentRuntimeVersion(major: 2, minor: 0, patch: 31),
    ]

    /// The oldest Antigravity the runtime drives (crow#2044): the older of the
    /// two the probe ran, 1.6.1 and 1.6.5 (crow#2043). A bundle's own floor
    /// (`ANTIGRAVITY_VERSION_FLOOR`) is used when it is higher, and a runtime
    /// test keeps the two equal.
    public static let antigravityMinimum = AgentRuntimeVersion(major: 1, minor: 6, patch: 1)

    /// `node --version` answers at once; 5 s only absorbs a loaded host.
    public static let nodeTimeout: Duration = .seconds(5)
    /// `claude --version` can take far longer than node: a native CLI's first
    /// start, or a slow filesystem, has been seen past a few seconds.
    public static let claudeTimeout: Duration = .seconds(20)
    /// `codex --version` is a native binary's banner, but an npm shim starts
    /// Node first: as long as `claude`'s.
    public static let codexTimeout: Duration = .seconds(20)
    /// The Codex sign-in probe (crow#1875): Node, then a `codex app-server`
    /// asked two questions. The probe ends within 14 s; this is crowd's
    /// own backstop. It runs after the host check, never inside it, so only
    /// `agent-runtime-status` waits on it: at most the check's 20 s plus
    /// this, inside every caller's wait (the CLI and the web give it 60 s).
    public static let codexAccountTimeout: Duration = .seconds(15)
    /// `opencode --version`: a native binary, or an npm shim that starts Node first.
    public static let opencodeTimeout: Duration = .seconds(20)
    /// The OpenCode sign-in probe (crow#2037): Node, then an `opencode serve`
    /// asked for its sign-ins. It ends within 14 s, as Codex's does, and
    /// runs beside it.
    public static let opencodeAccountTimeout: Duration = .seconds(15)
    /// `grok --version`: a native binary's banner.
    public static let grokTimeout: Duration = .seconds(20)
    /// The Grok Build sign-in probe (crow#2042): Node, then a `grok agent`
    /// asked for the ways to sign in. 2.x starts a service of its own, 5
    /// seconds as a rule and far more on a busy Mac, so the probe gets longer
    /// than the others: it ends within 33 s, and after the check's 20 s that is
    /// still inside every caller's wait (60 s).
    public static let grokAccountTimeout: Duration = .seconds(35)
    /// `agy --version`: a native binary's banner.
    public static let antigravityTimeout: Duration = .seconds(20)
    /// The Antigravity sign-in probe (crow#2044): Node, then `agy --version`
    /// and `agy login --status`, which get 20 s together
    /// (`ANTIGRAVITY_PROBE_TIMEOUT_MS`), so its own reason arrives.
    public static let antigravityAccountTimeout: Duration = .seconds(25)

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

    /// The first version token anywhere in `output`. `codex --version` prints
    /// `codex-cli 0.179.0`, so the version isn't the line's first token.
    public static func parseAnyVersion(_ output: String) -> AgentRuntimeVersion? {
        for token in output.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            if let v = AgentRuntimeVersion(String(token)) { return v }
        }
        return nil
    }

    /// Judge `codex` (crow#1872). Older than `minimum` (``codexMinimum``, or
    /// the bundle's floor when that is higher) is a problem: the runner's
    /// client refuses it at `initialize`, and ADR 0042 sets the floor.
    public static func checkCodex(
        path: String?, output: String?, minimum: AgentRuntimeVersion = codexMinimum
    ) -> AgentRuntimeComponentStatus {
        guard path != nil else {
            return .init(found: false, ok: false, problem:
                "Codex (`codex`) was not found. Install Codex \(minimum) or newer, or point defaults.binaries at it.")
        }
        guard let output, let version = parseAnyVersion(output) else {
            return .init(found: true, ok: false, problem:
                "`codex --version` reported no version within \(seconds(codexTimeout)) s.")
        }
        let shown = version.description
        guard version >= minimum else {
            return .init(found: true, version: shown, ok: false, problem:
                "Codex \(shown) is older than \(minimum), the oldest the Agent SDK runtime can start. Update Codex.")
        }
        return .init(found: true, version: shown, ok: true)
    }

    /// Judge `opencode` (crow#2037). Older than `minimum` (``opencodeMinimum``,
    /// or the bundle's floor when that is higher) is a problem: the runner
    /// refuses it. `opencode --version` prints `opencode v2.6.7`, and OpenCode
    /// 1 only `1.1.29`.
    public static func checkOpencode(
        path: String?, output: String?, minimum: AgentRuntimeVersion = opencodeMinimum
    ) -> AgentRuntimeComponentStatus {
        guard path != nil else {
            return .init(found: false, ok: false, problem:
                "OpenCode (`opencode`) was not found. Install OpenCode \(minimum) or newer, or point defaults.binaries at it.")
        }
        guard let output, let version = parseAnyVersion(output) else {
            return .init(found: true, ok: false, problem:
                "`opencode --version` reported no version within \(seconds(opencodeTimeout)) s.")
        }
        let shown = version.description
        guard version >= minimum else {
            return .init(found: true, version: shown, ok: false, problem:
                "OpenCode \(shown) is older than \(minimum), the oldest the Agent SDK runtime can start."
                    + (version.major < 2 ? " OpenCode 1 has a different API." : "") + " Update OpenCode.")
        }
        return .init(found: true, version: shown, ok: true)
    }

    /// Judge `grok` (crow#2042). A version below its major's floor, or of a
    /// major older than all of them, is a problem: the runner refuses it. A
    /// newer major passes. `grok --version` prints `grok 2.0.31 (6601fc1d2a9d,
    /// public 1.0.122) [unified]`, whose first version is the one that counts.
    public static func checkGrok(
        path: String?, output: String?, minimums: [AgentRuntimeVersion] = grokMinimums
    ) -> AgentRuntimeComponentStatus {
        let floors = minimums.sorted()
        let wanted = floors.map(\.description).joined(separator: " (or ") + String(repeating: ")", count: max(0, floors.count - 1))
        guard path != nil else {
            return .init(found: false, ok: false, problem:
                "Grok Build (`grok`) was not found. Install Grok Build \(wanted) or newer, or point defaults.binaries at it.")
        }
        guard let output, let version = parseAnyVersion(output) else {
            return .init(found: true, ok: false, problem:
                "`grok --version` reported no version within \(seconds(grokTimeout)) s.")
        }
        let shown = version.description
        let floor = floors.first { $0.major == version.major } ?? floors.first { version < $0 }
        if let floor, version < floor {
            return .init(found: true, version: shown, ok: false, problem:
                "Grok Build \(shown) is older than \(floor), the oldest \(floor.major).x the Agent SDK runtime can start. Update Grok Build.")
        }
        return .init(found: true, version: shown, ok: true)
    }

    /// Judge `agy` (crow#2044). Older than `minimum` (``antigravityMinimum``, or
    /// the bundle's floor when that is higher) is a problem: the runner refuses it.
    public static func checkAntigravity(
        path: String?, output: String?, minimum: AgentRuntimeVersion = antigravityMinimum
    ) -> AgentRuntimeComponentStatus {
        guard path != nil else {
            return .init(found: false, ok: false, problem:
                "Antigravity (`agy`) was not found. Install Antigravity \(minimum) or newer, or point defaults.binaries at it.")
        }
        guard let output, let version = parseAnyVersion(output) else {
            return .init(found: true, ok: false, problem:
                "`agy --version` reported no version within \(seconds(antigravityTimeout)) s.")
        }
        let shown = version.description
        guard version >= minimum else {
            return .init(found: true, version: shown, ok: false, problem:
                "Antigravity \(shown) is older than \(minimum), the oldest the Agent SDK runtime can start. Update Antigravity.")
        }
        return .init(found: true, version: shown, ok: true)
    }

    private static func seconds(_ d: Duration) -> Int64 { d.components.seconds }
}
