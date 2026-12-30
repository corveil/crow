import CrowAntigravity
import CrowClaude
import CrowCodex
import CrowCore
import CrowGrok
import CrowIPC
import CrowOpenCode
import Foundation

/// crowd's Agent SDK runtime host check (crow#1615): is the bundle there, and
/// do this host's `node`, `claude`, `codex` (crow#1872), `opencode`
/// (crow#2037), `grok` (crow#2042) and `agy` (crow#2044) run it? For a Codex it can start, is Codex signed in, and how
/// much of its plan is used (crow#1875): the bundle's runner asks a `codex
/// app-server` of its own. For an OpenCode it can start, is Crow's OpenCode
/// signed in (crow#2037): the runner asks an `opencode serve` of its own. And
/// for a Grok Build or an Antigravity it can start, is that signed in
/// (crow#2042, crow#2044).
///
/// The sign-in probes run after the host check, side by side: whether a
/// harness can start never waits on them (``status(refresh:)``), and only
/// `agent-runtime-status` does (``statusWithAccount(refresh:)``), for at
/// most ``AgentRuntimeHost/grokAccountTimeout`` past the check, the longest.
///
/// Runs once off the startup path, again when `configReloaded` fires, and on
/// `agent-runtime-status` with `refresh: true`; otherwise answers from the
/// cache. Concurrent asks share one check. It never blocks or fails crowd's
/// startup, and logs one line per distinct result.
actor AgentRuntimeStatusService {
    /// Runs `<binary> <arg>` and returns its output, or "" on failure or timeout.
    typealias Runner = @Sendable (_ binary: String, _ arg: String, _ timeout: Duration) async -> String
    /// Runs `<node> <runner> --codex-account <codex>` and returns its output,
    /// or "" on failure or timeout (crow#1875).
    /// `--opencode-account <opencode>` for OpenCode (crow#2037),
    /// `--grok-account <grok>` for Grok Build (crow#2042), and
    /// `--antigravity-account <agy>` for Antigravity (crow#2044).
    typealias AccountProbe = @Sendable (_ node: String, _ runner: String, _ binary: String, _ timeout: Duration) async -> String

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
        /// Codex's sign-in and usage (crow#1875). Never a credential file:
        /// the probe asks Codex's `account/read`.
        var probeCodexAccount: AccountProbe = { _, _, _, _ in "" }
        /// The `opencode` an OpenCode runner would start (the OpenCode agent's
        /// `launchBinary()`), crow#2037.
        var findOpencode: @Sendable () -> String? = { nil }
        /// Whether Crow's OpenCode is signed in (crow#2037), as OpenCode says.
        var probeOpencodeAccount: AccountProbe = { _, _, _, _ in "" }
        /// The `grok` a Grok Build runner would start (the Grok agent's
        /// `launchBinary()`), crow#2042.
        var findGrok: @Sendable () -> String? = { nil }
        /// Whether Grok Build is signed in (crow#2042), as Grok says.
        var probeGrokAccount: AccountProbe = { _, _, _, _ in "" }
        /// The `agy` an Antigravity runner would start (the Antigravity agent's
        /// `launchBinary()`), crow#2044.
        var findAntigravity: @Sendable () -> String? = { nil }
        /// Whether Antigravity is signed in (crow#2044), as `agy` says.
        var probeAntigravityAccount: AccountProbe = { _, _, _, _ in "" }

        static let live = Host(
            loadBundle: { AgentRuntimeBundle.load() },
            findNode: { liveNode() },
            findClaude: { ClaudeCodeAgent().launchBinary() },
            findCodex: { OpenAICodexAgent().launchBinary() },
            run: { binary, arg, timeout in
                await BinaryIdentityProbe.run(binary, arg, runner: ProcessShellRunner(), timeoutNanos: nanos(timeout))
            },
            probeCodexAccount: { node, runner, codex, timeout in
                await BinaryIdentityProbe.run(
                    arguments: [node, runner, "--codex-account", codex], runner: ProcessShellRunner(),
                    timeoutNanos: nanos(timeout))
            },
            findOpencode: { OpenCodeAgent().launchBinary() },
            probeOpencodeAccount: { node, runner, opencode, timeout in
                await BinaryIdentityProbe.run(
                    arguments: [node, runner, "--opencode-account", opencode], runner: ProcessShellRunner(),
                    timeoutNanos: nanos(timeout))
            },
            findGrok: { GrokAgent().launchBinary() },
            probeGrokAccount: { node, runner, grok, timeout in
                await BinaryIdentityProbe.run(
                    arguments: [node, runner, "--grok-account", grok], runner: ProcessShellRunner(),
                    timeoutNanos: nanos(timeout))
            },
            findAntigravity: { AntigravityAgent().launchBinary() },
            probeAntigravityAccount: { node, runner, agy, timeout in
                await BinaryIdentityProbe.run(
                    arguments: [node, runner, "--antigravity-account", agy], runner: ProcessShellRunner(),
                    timeoutNanos: nanos(timeout))
            })

        private static func nanos(_ timeout: Duration) -> UInt64 {
            let c = timeout.components
            return UInt64(c.seconds) * 1_000_000_000 + UInt64(c.attoseconds / 1_000_000_000)
        }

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
    /// Codex's plan windows: the probe's read, and every Codex SDK session's
    /// rate-limit updates, which the supervisor records (crow#1875).
    nonisolated let codexUsage: CodexUsageLedger
    private var cached: AgentRuntimeStatus? {
        didSet { latestBox.set(cached) }
    }
    /// ``cached``, readable without awaiting the actor (crow#1875): the
    /// engine's choice of runtime for a new Codex Manager, job or review is
    /// synchronous, and reads the last check rather than running one.
    private nonisolated let latestBox = LatestStatus()
    private var inFlight: Task<AgentRuntimeStatus, Never>?
    /// The last sign-in probe's answer, carried into each new check's status
    /// until the probe that check starts answers (crow#1875).
    private var account: CodexAccountStatus?
    /// The sign-in probe running, if any. A newer check's probe replaces it.
    private var accountInFlight: Task<Void, Never>?
    private var accountGeneration = 0
    /// The same for Crow's OpenCode (crow#2037).
    private var opencodeAccount: OpencodeAccountStatus?
    private var opencodeAccountInFlight: Task<Void, Never>?
    private var opencodeAccountGeneration = 0
    private var lastOpencodeAccountLogged: String?
    /// The same for Grok Build (crow#2042).
    private var grokAccount: GrokAccountStatus?
    private var grokAccountInFlight: Task<Void, Never>?
    private var grokAccountGeneration = 0
    private var lastGrokAccountLogged: String?
    /// The same for Antigravity (crow#2044).
    private var antigravityAccount: AntigravityAccountStatus?
    private var antigravityAccountInFlight: Task<Void, Never>?
    private var antigravityAccountGeneration = 0
    private var lastAntigravityAccountLogged: String?
    private var lastLogged: String?
    private var lastAccountLogged: String?
    /// Asks that joined a check already running (tests observe the coalescing).
    private(set) var joinedChecks = 0

    init(
        host: Host = .live, codexUsage: CodexUsageLedger = CodexUsageLedger(),
        log: @escaping @Sendable (String) -> Void
    ) {
        self.host = host
        self.codexUsage = codexUsage
        self.log = log
    }

    /// The cached result, or a fresh check when there is none yet or `refresh`
    /// asks for one. A check already running is joined, not repeated.
    ///
    /// Never waits on a sign-in probe (crow#1875 review): a session's start
    /// asks this, and whether a harness can start doesn't depend on the
    /// sign-in. Its accounts are the last probes' answers.
    func status(refresh: Bool = false) async -> AgentRuntimeStatus {
        if let inFlight {
            joinedChecks += 1
            return await inFlight.value
        }
        if !refresh, let cached { return cached }
        let host = self.host
        // The task finishes the check on the actor before it returns, so a
        // caller that joined it finds the sign-in probe it started.
        let task = Task { self.finishCheck(await Self.check(host), host: host) }
        inFlight = task
        return await task.value
    }

    /// ``status(refresh:)``, then each sign-in as of the probe running
    /// (the one that check started, or one already going): what
    /// `agent-runtime-status` answers. At most the check's 20 s plus
    /// ``AgentRuntimeHost/grokAccountTimeout``, the longest of them.
    func statusWithAccount(refresh: Bool = false) async -> AgentRuntimeStatus {
        let checked = await status(refresh: refresh)
        // A newer check may replace the probe while this waits: wait for that one.
        while let pending = accountInFlight ?? opencodeAccountInFlight ?? grokAccountInFlight
            ?? antigravityAccountInFlight { await pending.value }
        return cached ?? checked
    }

    private func finishCheck(_ checked: Checked, host: Host) -> AgentRuntimeStatus {
        inFlight = nil
        report(checked.status)
        var status = checked.status
        if status.ready(for: .codex) {
            status.codexAccount = account
        } else {
            account = nil
            accountGeneration += 1
            accountInFlight = nil
        }
        if status.ready(for: .opencode) {
            status.opencodeAccount = opencodeAccount
        } else {
            opencodeAccount = nil
            opencodeAccountGeneration += 1
            opencodeAccountInFlight = nil
        }
        if status.ready(for: .grok) {
            status.grokAccount = grokAccount
        } else {
            grokAccount = nil
            grokAccountGeneration += 1
            grokAccountInFlight = nil
        }
        if status.ready(for: .antigravity) {
            status.antigravityAccount = antigravityAccount
        } else {
            antigravityAccount = nil
            antigravityAccountGeneration += 1
            antigravityAccountInFlight = nil
        }
        cached = status
        if let probe = checked.accountProbe { startAccountProbe(probe, host: host) }
        if let probe = checked.opencodeAccountProbe { startOpencodeAccountProbe(probe, host: host) }
        if let probe = checked.grokAccountProbe { startGrokAccountProbe(probe, host: host) }
        if let probe = checked.antigravityAccountProbe { startAntigravityAccountProbe(probe, host: host) }
        return status
    }

    /// Ask Codex for its sign-in, off the check's path (crow#1875).
    private func startAccountProbe(_ probe: Checked.AccountProbe, host: Host) {
        accountGeneration += 1
        let generation = accountGeneration
        accountInFlight = Task {
            let out = await host.probeCodexAccount(
                probe.node, probe.runner, probe.binary, AgentRuntimeHost.codexAccountTimeout)
            self.finishAccountProbe(CodexAccountStatus(probeOutput: out, checkedAt: Date()), generation: generation)
        }
    }

    private func finishAccountProbe(_ answer: CodexAccountStatus, generation: Int) {
        // A newer check started its own probe, or found no Codex to ask.
        guard generation == accountGeneration else { return }
        accountInFlight = nil
        account = answer
        if let limits = answer.rateLimits { codexUsage.record(limits, at: answer.checkedAt) }
        // Signed out or on an API key: no plan, so no windows to show, not
        // even another sign-in's. A failed ask keeps what was seen.
        if answer.state != nil, !answer.hasPlanWindows { codexUsage.clear() }
        if var status = cached, status.ready(for: .codex) {
            status.codexAccount = answer
            cached = status
        }
        reportAccount(answer)
    }

    /// Ask Crow's OpenCode for its sign-ins, off the check's path (crow#2037).
    private func startOpencodeAccountProbe(_ probe: Checked.AccountProbe, host: Host) {
        opencodeAccountGeneration += 1
        let generation = opencodeAccountGeneration
        opencodeAccountInFlight = Task {
            let out = await host.probeOpencodeAccount(
                probe.node, probe.runner, probe.binary, AgentRuntimeHost.opencodeAccountTimeout)
            self.finishOpencodeAccountProbe(
                OpencodeAccountStatus(probeOutput: out, checkedAt: Date()), generation: generation)
        }
    }

    private func finishOpencodeAccountProbe(_ answer: OpencodeAccountStatus, generation: Int) {
        // A newer check started its own probe, or found no OpenCode to ask.
        guard generation == opencodeAccountGeneration else { return }
        opencodeAccountInFlight = nil
        opencodeAccount = answer
        if var status = cached, status.ready(for: .opencode) {
            status.opencodeAccount = answer
            cached = status
        }
        let line = Self.opencodeAccountLogLine(answer)
        guard line != lastOpencodeAccountLogged else { return }
        lastOpencodeAccountLogged = line
        log(line)
    }

    /// Ask Grok Build how it is signed in, off the check's path (crow#2042).
    private func startGrokAccountProbe(_ probe: Checked.AccountProbe, host: Host) {
        grokAccountGeneration += 1
        let generation = grokAccountGeneration
        grokAccountInFlight = Task {
            let out = await host.probeGrokAccount(
                probe.node, probe.runner, probe.binary, AgentRuntimeHost.grokAccountTimeout)
            self.finishGrokAccountProbe(GrokAccountStatus(probeOutput: out, checkedAt: Date()), generation: generation)
        }
    }

    private func finishGrokAccountProbe(_ answer: GrokAccountStatus, generation: Int) {
        // A newer check started its own probe, or found no Grok Build to ask.
        guard generation == grokAccountGeneration else { return }
        grokAccountInFlight = nil
        grokAccount = answer
        if var status = cached, status.ready(for: .grok) {
            status.grokAccount = answer
            cached = status
        }
        let line = Self.grokAccountLogLine(answer)
        guard line != lastGrokAccountLogged else { return }
        lastGrokAccountLogged = line
        log(line)
    }

    /// Ask Antigravity whether it is signed in, off the check's path (crow#2044).
    private func startAntigravityAccountProbe(_ probe: Checked.AccountProbe, host: Host) {
        antigravityAccountGeneration += 1
        let generation = antigravityAccountGeneration
        antigravityAccountInFlight = Task {
            let out = await host.probeAntigravityAccount(
                probe.node, probe.runner, probe.binary, AgentRuntimeHost.antigravityAccountTimeout)
            self.finishAntigravityAccountProbe(
                AntigravityAccountStatus(probeOutput: out, checkedAt: Date()), generation: generation)
        }
    }

    private func finishAntigravityAccountProbe(_ answer: AntigravityAccountStatus, generation: Int) {
        // A newer check started its own probe, or found no Antigravity to ask.
        guard generation == antigravityAccountGeneration else { return }
        antigravityAccountInFlight = nil
        antigravityAccount = answer
        if var status = cached, status.ready(for: .antigravity) {
            status.antigravityAccount = answer
            cached = status
        }
        let line = answer.warning.map { "WARNING: " + $0 } ?? "Antigravity sign-in: signed in."
        guard line != lastAntigravityAccountLogged else { return }
        lastAntigravityAccountLogged = line
        log(line)
    }

    /// The last check's result, nil before the first one finishes. Never
    /// runs a check.
    nonisolated var latest: AgentRuntimeStatus? { latestBox.get() }

    /// `NSLock`, not `OSAllocatedUnfairLock`, which Linux doesn't have.
    private final class LatestStatus: @unchecked Sendable {
        private let lock = NSLock()
        private var value: AgentRuntimeStatus?
        func get() -> AgentRuntimeStatus? { lock.withLock { value } }
        func set(_ status: AgentRuntimeStatus?) { lock.withLock { value = status } }
    }

    /// Start a check without waiting for it (startup, `configReloaded`).
    nonisolated func refreshInBackground() {
        Task { _ = await self.status(refresh: true) }
    }

    /// A host check's result, and what its sign-in probes would run: each set
    /// only for a harness the runtime can start here, since its
    /// runner is the one that asks, through the same client a session uses.
    struct Checked: Sendable {
        struct AccountProbe: Sendable { var node: String; var runner: String; var binary: String }
        var status: AgentRuntimeStatus
        var accountProbe: AccountProbe?
        var opencodeAccountProbe: AccountProbe?
        var grokAccountProbe: AccountProbe?
        var antigravityAccountProbe: AccountProbe?
    }

    static func check(_ host: Host) async -> Checked {
        let loaded = host.loadBundle()
        let bundle = AgentRuntimeBundle.status(loaded)
        let versions = try? loaded.get().versions
        let nodeMin = versions.flatMap { AgentRuntimeVersion($0.nodeMin) } ?? AgentRuntimeHost.defaultNodeMinimum
        let expectedClaude = versions.flatMap { AgentRuntimeVersion($0.claudeCodeVersion) }
        let codexMin = versions?.codexFloor ?? AgentRuntimeHost.codexMinimum
        let opencodeMin = versions?.opencodeFloor ?? AgentRuntimeHost.opencodeMinimum
        let grokMins = versions?.grokFloors ?? AgentRuntimeHost.grokMinimums
        let antigravityMin = versions?.antigravityFloor ?? AgentRuntimeHost.antigravityMinimum

        let nodePath = host.findNode()
        let claudePath = host.findClaude()
        let codexPath = host.findCodex()
        let opencodePath = host.findOpencode()
        let grokPath = host.findGrok()
        let antigravityPath = host.findAntigravity()
        async let nodeOut = version(nodePath, host, AgentRuntimeHost.nodeTimeout)
        async let claudeOut = version(claudePath, host, AgentRuntimeHost.claudeTimeout)
        async let codexOut = version(codexPath, host, AgentRuntimeHost.codexTimeout)
        async let opencodeOut = version(opencodePath, host, AgentRuntimeHost.opencodeTimeout)
        async let grokOut = version(grokPath, host, AgentRuntimeHost.grokTimeout)
        async let antigravityOut = version(antigravityPath, host, AgentRuntimeHost.antigravityTimeout)
        let node = AgentRuntimeHost.checkNode(path: nodePath, output: await nodeOut, minimum: nodeMin)
        let claude = AgentRuntimeHost.checkClaude(path: claudePath, output: await claudeOut, expected: expectedClaude)
        let codex = AgentRuntimeHost.checkCodex(path: codexPath, output: await codexOut, minimum: codexMin)
        let opencode = AgentRuntimeHost.checkOpencode(
            path: opencodePath, output: await opencodeOut, minimum: opencodeMin)
        let grok = AgentRuntimeHost.checkGrok(path: grokPath, output: await grokOut, minimums: grokMins)
        let antigravity = AgentRuntimeHost.checkAntigravity(
            path: antigravityPath, output: await antigravityOut, minimum: antigravityMin)
        let status = AgentRuntimeStatus(
            bundle: bundle, node: node, claude: claude, codex: codex, opencode: opencode, grok: grok,
            antigravity: antigravity)
        guard let nodePath, let runner = try? loaded.get().runnerScript.path else { return Checked(status: status) }
        func probe(_ harness: AgentRuntimeHarness, _ binary: String?) -> Checked.AccountProbe? {
            guard status.ready(for: harness), let binary else { return nil }
            return .init(node: nodePath, runner: runner, binary: binary)
        }
        return Checked(
            status: status, accountProbe: probe(.codex, codexPath), opencodeAccountProbe: probe(.opencode, opencodePath),
            grokAccountProbe: probe(.grok, grokPath), antigravityAccountProbe: probe(.antigravity, antigravityPath))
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

    /// One line per distinct sign-in answer, after the host check's own.
    private func reportAccount(_ account: CodexAccountStatus) {
        let line = Self.accountLogLine(account)
        guard line != lastAccountLogged else { return }
        lastAccountLogged = line
        log(line)
    }

    /// The host check's line. Codex's sign-in has its own
    /// (``accountLogLine(_:)``): it answers later.
    static func logLine(_ status: AgentRuntimeStatus) -> String {
        let warnings = status.warnings.isEmpty ? "" : " Warning: " + status.warnings.joined(separator: " ")
        guard status.ready else {
            return "WARNING: Agent SDK runtime not ready: " + status.problems.joined(separator: " ") + warnings
        }
        let codex = status.codex.ok ? ", Codex \(status.codex.version ?? "?")" : ""
        let opencode = status.opencode.ok ? ", OpenCode \(status.opencode.version ?? "?")" : ""
        let grok = status.grok.ok ? ", Grok Build \(status.grok.version ?? "?")" : ""
        let antigravity = status.antigravity.ok ? ", Antigravity \(status.antigravity.version ?? "?")" : ""
        return "Agent SDK runtime ready: protocol \(status.bundle.protocolVersion ?? 0), "
            + "SDK \(status.bundle.sdkVersion ?? "?"), Node \(status.node.version ?? "?"), "
            + "Claude Code \(status.claude.ok ? status.claude.version ?? "?" : "not ready")\(codex)\(opencode)\(grok)\(antigravity)." + warnings
    }

    /// Codex's sign-in, in words: the state and method, never the plan's
    /// owner. A signed-out or failed answer is a warning.
    static func accountLogLine(_ account: CodexAccountStatus) -> String {
        if let warning = account.warning { return "WARNING: " + warning }
        switch account.state {
        case .signedIn?: return "Codex sign-in: signed in" + (account.method.map { " (\($0))" } ?? "") + "."
        case .notRequired?: return "Codex sign-in: none needed (its provider has its own key)."
        case .signedOut?, nil: return "Codex sign-in: signed out."
        }
    }

    /// Crow's OpenCode's sign-ins, in words (crow#2037): how many, not which.
    static func opencodeAccountLogLine(_ account: OpencodeAccountStatus) -> String {
        if let warning = account.warning { return "WARNING: " + warning }
        let count = account.providers.count
        let providers = "\(count) provider\(count == 1 ? "" : "s")"
        return account.state == .signedIn
            ? "Crow's OpenCode sign-in: signed in (\(providers))."
            : "Crow's OpenCode sign-in: none stored; \(providers) from the environment."
    }

    /// Grok Build's sign-in, in words (crow#2042).
    static func grokAccountLogLine(_ account: GrokAccountStatus) -> String {
        if let warning = account.warning { return "WARNING: " + warning }
        return account.state == .signedIn
            ? "Grok Build sign-in: signed in." : "Grok Build sign-in: none stored; it has an API key."
    }
}

extension AgentRuntimeStatus {
    /// The `agent-runtime-status` payload. No absolute paths, like `agents list`.
    var json: [String: JSONValue] { json(codexUsage: []) }

    /// The payload, with Codex's latest plan windows (crow#1875) under
    /// `codex_account.usage`: the probe's read merged with what Codex SDK
    /// sessions reported since, each window its newest. Never an email,
    /// a token or a path.
    func json(codexUsage: [CodexUsageLedger.Reading]) -> [String: JSONValue] {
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
                "opencode_min": str(bundle.opencodeMin),
                // One floor for each major (crow#2042).
                "grok_min": bundle.grokMin.map { .array($0.map { .string($0) }) } ?? .null,
                "antigravity_min": str(bundle.antigravityMin),
                // What the bundle's runner starts (crow#1872); null from a
                // bundle built before it, whose runner starts claude only.
                "harnesses": bundle.harnesses.map { .array($0.map { .string($0) }) } ?? .null,
                "problem": str(bundle.problem),
            ]),
            "node": component(node),
            "claude": component(claude),
            "codex": component(codex),
            "opencode": component(opencode),
            "grok": component(grok),
            "antigravity": component(antigravity),
            "ready": .bool(ready),
            // Which harnesses this host can start (crow#1872): the binary
            // passes and the bundle's runner starts it. The runner a start
            // spawns says so again in its welcome.
            "harnesses": .object([
                AgentRuntimeHarness.claude.rawValue: .bool(ready(for: .claude)),
                AgentRuntimeHarness.codex.rawValue: .bool(ready(for: .codex)),
                AgentRuntimeHarness.opencode.rawValue: .bool(ready(for: .opencode)),
                AgentRuntimeHarness.grok.rawValue: .bool(ready(for: .grok)),
                AgentRuntimeHarness.antigravity.rawValue: .bool(ready(for: .antigravity)),
            ]),
            "codex_account": codexAccount.map { Self.accountJSON($0, usage: codexUsage) } ?? .null,
            "opencode_account": opencodeAccount.map(Self.accountJSON) ?? .null,
            "grok_account": grokAccount.map(Self.accountJSON) ?? .null,
            "antigravity_account": antigravityAccount.map(Self.accountJSON) ?? .null,
        ]
    }

    /// Antigravity's sign-in (crow#2044): its state, never a token, a key or an account's name.
    private static func accountJSON(_ account: AntigravityAccountStatus) -> JSONValue {
        func str(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
        return .object([
            "state": str(account.state?.rawValue),
            "sign_in_command": .string(AntigravityAccountStatus.signInCommand),
            "problem": str(account.problem),
            "checked_at": .string(ISO8601DateFormatter().string(from: account.checkedAt)),
        ])
    }

    /// Grok Build's sign-in (crow#2042): its state, never a token, a key or an account's name.
    private static func accountJSON(_ account: GrokAccountStatus) -> JSONValue {
        func str(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
        return .object([
            "state": str(account.state?.rawValue),
            "sign_in_command": .string(GrokAccountStatus.signInCommand),
            "problem": str(account.problem),
            "checked_at": .string(ISO8601DateFormatter().string(from: account.checkedAt)),
        ])
    }

    /// Crow's OpenCode's sign-ins (crow#2037): provider names and how each is
    /// connected, never a key. `sign_in_command` is what the operator runs in
    /// a terminal; it names Crow's database under `$HOME`, and a path of its
    /// own only for an `opencode` that `defaults.binaries` points at.
    private static func accountJSON(_ account: OpencodeAccountStatus) -> JSONValue {
        func str(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
        return .object([
            "state": str(account.state?.rawValue),
            "providers": .array(account.providers.map { provider in
                .object(["name": .string(provider.name), "source": .string(provider.source), "variable": str(provider.variable)])
            }),
            "sign_in_command": str(account.signInCommand),
            "problem": str(account.problem),
            "checked_at": .string(ISO8601DateFormatter().string(from: account.checkedAt)),
        ])
    }

    private static func accountJSON(_ account: CodexAccountStatus, usage: [CodexUsageLedger.Reading]) -> JSONValue {
        func str(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
        let iso = ISO8601DateFormatter()
        let windows: [JSONValue] = usage.map { reading in
            .object([
                "window": .string(reading.limit.window),
                "status": .string(reading.limit.status.rawValue),
                "used_percent": reading.limit.usedPercent.map { .double($0) } ?? .null,
                "resets_at": str(reading.limit.resetsAt),
                "observed_at": .string(iso.string(from: reading.observedAt)),
            ])
        }
        return .object([
            "state": str(account.state?.rawValue),
            "method": str(account.method),
            "plan_type": str(account.planType),
            "problem": str(account.problem),
            "checked_at": .string(iso.string(from: account.checkedAt)),
            "usage": .array(windows),
        ])
    }
}
