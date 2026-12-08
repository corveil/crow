import CrowClaude
import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Which Claude account each Agent SDK session runs as, whether it is signed
/// in, and Claude Code's own sign-in and sign-out (crow#1616).
///
/// **Crow never reads, stores or sends a credential.** It runs the unmodified
/// `claude auth status --json`, `claude auth login --<method>` and `claude
/// auth logout`, passes only the one-time code to the login's stdin, and asks
/// the Agent SDK runtime's probe for the account it reports. It opens no
/// credentials file and no Keychain item. The code, the sign-in link and the
/// environment never appear in a log line, an error or an RPC echo.
///
/// Every command runs through ``ClaudeChildProcess``: `claude` as the Claude
/// agent resolves it (`launchBinary()`), exactly the account's
/// `claudeProcessEnvironment`, its own process group.
///
/// - **Status** (`claude-auth-status`) is cached for a minute, joined while a
///   check runs, and re-run on Recheck, after any sign-in or sign-out (even a
///   cancelled one) and when the real path of `claude` changes.
/// - **Sign-in** is one flow per account; starting another replaces it. A flow
///   is stopped after ``ClaudeAuth/flowLifetime``.
/// - Every flow end and sign-out pushes `claude-auth-changed` so an open
///   Settings card repaints.
actor ClaudeAuthService {
    static let pushMethod = "claude-auth-changed"
    static let notFoundProblem = "Claude Code (`claude`) was not found."
    static let statusTimedOutProblem = "Claude Code did not answer `claude auth status` in time."
    static let statusFailedProblem = "Could not run `claude auth status`."
    static let unknownFlowMessage = "That sign-in is no longer running. Start sign-in again."
    static let noCodeMessage = "This sign-in finishes in the browser and takes no code."

    /// What the service reads from and runs on the host. Injected so tests
    /// run a fake `claude` and probe.
    struct Host: Sendable {
        /// The `claude` to run (the Claude agent's `launchBinary()`).
        var findClaude: @Sendable () -> String?
        /// The probe command without its `--probe --claude <path>`: `node` and
        /// the runtime script. Nil when the runtime can't run here.
        var probeCommand: @Sendable () -> [String]?
        /// The login-shell environment.
        var loginEnv: @Sendable () -> [String: String]
        var workspaces: @Sendable () -> [WorkspaceInfo]
        var home: String
        /// `AgentRuntimeEnvironment.claudeProcessEnvironment`.
        var processEnvironment: @Sendable (ClaudeAccount, [String: String]) -> [String: String]
        var realPath: @Sendable (String) -> String = { ClaudeAccounts.realPath($0) }
        var tempRoot: URL = FileManager.default.temporaryDirectory
        var commandTimeout: Duration = ClaudeAuth.commandTimeout
        /// The probe's own deadline is 25 s; this bounds the whole process.
        var probeTimeout: Duration = .seconds(35)
        var flowLifetime: Duration = ClaudeAuth.flowLifetime
        /// How long a flow may take to show its link before it is stopped.
        var linkTimeout: Duration = .seconds(45)
        /// With a server callback, how long to wait for the captured link once
        /// the printed one is there, before using the printed one.
        var captureGrace: Duration = .seconds(5)
        var capturePoll: Duration = .milliseconds(100)

        static func live(devRoot: String) -> Host {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            return Host(
                findClaude: { ClaudeCodeAgent().launchBinary() },
                probeCommand: {
                    guard case .success(let bundle) = AgentRuntimeBundle.load(), bundle.problem == nil,
                          let node = AgentRuntimeStatusService.Host.liveNode() else { return nil }
                    return [node, bundle.script.path]
                },
                loginEnv: { ShellEnvironment.shared.env },
                workspaces: { ConfigStore.loadConfig(devRoot: devRoot)?.workspaces ?? [] },
                home: home,
                processEnvironment: { account, base in
                    AgentRuntimeEnvironment.claudeProcessEnvironment(account: account, base: base, home: home)
                })
        }
    }

    /// One account as the last check found it.
    struct AccountStatus: Sendable {
        var account: ClaudeAccount
        var signedIn: Bool
        var info: ClaudeAuth.AccountInfo?
        var method: ClaudeAuth.AuthMethod?
        var label: String?
        var usage: JSONValue = .null
        var problem: String?
    }

    struct Report: Sendable {
        var accounts: [AccountStatus]
        var claudeFound: Bool
        var checkedAt: Date
    }

    struct LoginStart: Sendable, Equatable {
        var flowID: String
        var url: String
        var acceptsCode: Bool
    }

    private struct Flow {
        var id: String
        var accountID: String
        var child: ClaudeChildProcess
        var directory: URL
        var environment: [String: String]
        var claude: String
        var acceptsCode = false
        var codeSent = false
        var cancelled = false
        var expired = false
        /// The link reached the caller; before that, any end is "stopped
        /// before it showed a sign-in link".
        var linkShown = false
        var tasks: [Task<Void, Never>] = []
    }

    private let host: Host
    private let push: @Sendable (String) async -> Void
    private let log: @Sendable (String) -> Void

    private var cached: (key: String, at: Date, report: Report)?
    private var inFlight: (token: UUID, key: String, generation: Int, task: Task<Report, Never>)?
    /// Bumped whenever something may have changed an account, so a check that
    /// started before can't be cached after.
    private var generation = 0
    private var flows: [String: Flow] = [:]
    private var flowByAccount: [String: String] = [:]

    init(
        host: Host,
        push: @escaping @Sendable (String) async -> Void = { _ in },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.host = host
        self.push = push
        self.log = log
    }

    // MARK: - Status

    /// Accounts with their status, from the cache unless it is stale, `refresh`
    /// asks, or `claude` was replaced since.
    func status(refresh: Bool = false) async -> Report {
        let claude = host.findClaude()
        let key = claude.map(host.realPath) ?? ""
        if !refresh, let cached, cached.key == key,
           Date().timeIntervalSince(cached.at) < ClaudeAuth.statusCacheLifetime {
            return cached.report
        }
        if let inFlight, inFlight.key == key, inFlight.generation == generation {
            return await inFlight.task.value
        }
        let host = self.host
        let token = UUID()
        let started = generation
        let task = Task { await Self.check(host: host, claude: claude) }
        inFlight = (token, key, started, task)
        let report = await task.value
        if inFlight?.token == token { inFlight = nil }
        if started == generation { cached = (key, Date(), report) }
        return report
    }

    /// The `claude-auth-status` payload.
    func statusJSON(refresh: Bool = false) async -> [String: JSONValue] {
        let report = await status(refresh: refresh)
        let signingIn = Set(flowByAccount.keys)
        return Self.json(report, signingIn: signingIn)
    }

    /// Drop the cache: the next read checks again.
    func invalidate() {
        generation += 1
        cached = nil
        inFlight = nil
    }

    nonisolated func refreshInBackground() {
        Task { _ = await self.status(refresh: true) }
    }

    static func check(host: Host, claude: String?) async -> Report {
        let loginEnv = host.loginEnv()
        let accounts = ClaudeAccounts.resolve(
            workspaces: host.workspaces(), loginEnv: loginEnv, home: host.home, realPath: host.realPath)
        guard let claude else {
            return Report(
                accounts: accounts.map { AccountStatus(account: $0, signedIn: false, problem: notFoundProblem) },
                claudeFound: false, checkedAt: Date())
        }
        let probe = host.probeCommand()
        let results = await withTaskGroup(of: (Int, AccountStatus).self) { group in
            for (index, account) in accounts.enumerated() {
                group.addTask {
                    (index, await checkAccount(account, claude: claude, probe: probe, loginEnv: loginEnv, host: host))
                }
            }
            var out: [(Int, AccountStatus)] = []
            for await result in group { out.append(result) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return Report(accounts: results, claudeFound: true, checkedAt: Date())
    }

    static func checkAccount(
        _ account: ClaudeAccount, claude: String, probe: [String]?, loginEnv: [String: String], host: Host
    ) async -> AccountStatus {
        let env = host.processEnvironment(account, loginEnv)
        let auth = await ClaudeCommand.run(
            executable: claude, arguments: ["auth", "status", "--json"], environment: env, cwd: host.home,
            timeout: host.commandTimeout)
        let authSignedIn = auth.exitCode.map { ClaudeAuth.authStatusSignedIn(exitCode: $0, stdout: auth.stdout) }
            ?? false
        var status = AccountStatus(account: account, signedIn: authSignedIn)
        if auth.timedOut {
            status.problem = statusTimedOutProblem
        } else if auth.exitCode == nil {
            status.problem = statusFailedProblem
        }
        if let probe, let executable = probe.first {
            let result = await ClaudeCommand.run(
                executable: executable, arguments: Array(probe.dropFirst()) + ["--probe", "--claude", claude],
                environment: env, cwd: host.home, timeout: host.probeTimeout)
            if let parsed = parseProbe(result.stdout) {
                status.info = parsed.info
                status.usage = parsed.usage
            }
        }
        if let info = status.info, info.signedIn { status.signedIn = true }
        let described = ClaudeAuth.describe(status.info ?? ClaudeAuth.AccountInfo(), endpoint: account.endpoint(environment: env))
        status.method = described.method
        status.label = described.label
        return status
    }

    /// The probe's `{"type":"probe","ok":true,…}` line: its account, and its
    /// plan rate limits (`rate_limits_available`, `rate_limits`) or null.
    static func parseProbe(_ stdout: String) -> (info: ClaudeAuth.AccountInfo, usage: JSONValue)? {
        for line in stdout.split(whereSeparator: \.isNewline) {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONDecoder().decode([String: JSONValue].self, from: data),
                  object["type"]?.stringValue == "probe"
            else { continue }
            guard object["ok"]?.boolValue == true, let account = object["account"]?.objectValue else { return nil }
            let info = ClaudeAuth.AccountInfo(json: account.compactMapValues { $0.stringValue })
            var usage: JSONValue = .null
            if let u = object["usage"]?.objectValue, let available = u["rate_limits_available"]?.boolValue {
                var limits: JSONValue = .null
                if case .object = u["rate_limits"] ?? .null { limits = u["rate_limits"]! }
                usage = .object(["rate_limits_available": .bool(available), "rate_limits": limits])
            }
            return (info, usage)
        }
        return nil
    }

    static func json(_ report: Report, signingIn: Set<String>) -> [String: JSONValue] {
        func str(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
        let accounts: [JSONValue] = report.accounts.map { s in
            .object([
                "account": .string(s.account.id),
                "name": .string(s.account.name),
                "default": .bool(s.account.isDefault),
                "workspaces": .array(s.account.workspaces.map { .string($0) }),
                "signed_in": .bool(s.signedIn),
                "method": str(s.method?.rawValue),
                "label": str(s.label),
                "email": str(s.info?.email),
                "organization": str(s.info?.organization),
                "subscription_type": str(s.info?.subscriptionType),
                "token_source": str(s.info?.tokenSource),
                "api_key_source": str(s.info?.apiKeySource),
                "api_provider": str(s.info?.apiProvider),
                "usage": s.usage,
                "signing_in": .bool(signingIn.contains(s.account.id)),
                "problem": str(s.problem),
            ])
        }
        return [
            "accounts": .array(accounts),
            "claude_found": .bool(report.claudeFound),
            "checked_at": .string(ISO8601DateFormatter().string(from: report.checkedAt)),
        ]
    }

    // MARK: - Sign-in

    private func account(_ id: String) throws -> ClaudeAccount {
        let accounts = ClaudeAccounts.resolve(
            workspaces: host.workspaces(), loginEnv: host.loginEnv(), home: host.home, realPath: host.realPath)
        guard let account = accounts.first(where: { $0.id == id }) else {
            throw DaemonRPCError.invalidParams("No Claude account \(id). Recheck the accounts and try again.")
        }
        return account
    }

    /// Start `claude auth login --<method>` for an account and wait for its
    /// sign-in link.
    func startLogin(accountID: String, method: ClaudeAuth.Method, callback: ClaudeAuth.Callback) async throws
        -> LoginStart
    {
        let account = try account(accountID)
        guard let claude = host.findClaude() else { throw DaemonRPCError.applicationError(Self.notFoundProblem) }
        if let previous = flowByAccount[accountID] { cancel(flowID: previous) }

        let directory = try makeFlowDirectory()
        let helper = directory.appendingPathComponent("browser")
        do {
            try Self.writeBrowserHelper(helper, directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw DaemonRPCError.applicationError("Could not prepare Claude sign-in.")
        }
        var env = host.processEnvironment(account, host.loginEnv())
        // No browser opens on the host: the helper records the link instead.
        env["BROWSER"] = helper.path

        let child: ClaudeChildProcess
        do {
            child = try ClaudeChildProcess.start(
                executable: claude, arguments: ["auth", "login", method.flag], environment: env, cwd: directory.path)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw DaemonRPCError.applicationError("Could not start Claude Code.")
        }
        let flowID = UUID().uuidString.lowercased()
        var flow = Flow(
            id: flowID, accountID: accountID, child: child, directory: directory, environment: env, claude: claude)
        log("Claude sign-in started for account \(accountID) (\(method.rawValue), \(callback.rawValue) callback)")

        // From here the CLI has started, so every way this flow ends reports a
        // change: it may have saved an account even if it then failed.
        let (events, sink) = AsyncStream<LinkEvent>.makeStream()
        let reader = Task {
            var splitter = LineBuffer(cap: ClaudeAuth.outputCap)
            for await chunk in child.stdout {
                for line in splitter.feed(chunk) {
                    if let link = ClaudeAuth.printedLink(line) { sink.yield(.printed(link)) }
                }
            }
            if let rest = splitter.flush(), let link = ClaudeAuth.printedLink(rest) { sink.yield(.printed(link)) }
        }
        let capture = Task { [poll = host.capturePoll] in
            let file = directory.appendingPathComponent("url")
            while !Task.isCancelled {
                if let data = try? Data(contentsOf: file),
                   let link = ClaudeAuth.signInURL(String(decoding: data, as: UTF8.self)) {
                    sink.yield(.captured(link))
                    return
                }
                try? await Task.sleep(for: poll)
            }
        }
        let exitWatch = Task {
            _ = await child.waitForExit()
            sink.yield(.exited)
        }
        let linkTimer = Task { [timeout = host.linkTimeout] in
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { sink.yield(.timedOut) }
        }
        let lifetime = host.flowLifetime
        let expiry = Task { [weak self] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            await self?.expire(flowID: flowID)
        }
        flow.tasks = [reader, capture, exitWatch, linkTimer, expiry]
        flows[flowID] = flow
        flowByAccount[accountID] = flowID
        // Not one of `tasks`: it is the one that ends the flow.
        Task { [weak self] in
            let code = await child.waitForExit()
            await self?.flowEnded(flowID: flowID, exitCode: code)
        }

        let decision = await Self.decide(events: events, sink: sink, callback: callback, grace: host.captureGrace)
        linkTimer.cancel()
        guard let decision, flows[flowID] != nil, flows[flowID]?.cancelled == false else {
            // This flow has failed. A new start for the account must not
            // cancel it and turn its "failed" report into "cancelled".
            if flowByAccount[accountID] == flowID { flowByAccount[accountID] = nil }
            child.terminateGroup()
            throw DaemonRPCError.applicationError(ClaudeAuth.stoppedBeforeLinkMessage)
        }
        flows[flowID]?.linkShown = true
        flows[flowID]?.acceptsCode = decision.acceptsCode
        log("Claude sign-in link ready for account \(accountID) (\(decision.acceptsCode ? "code" : "callback"))")
        return LoginStart(flowID: flowID, url: decision.url, acceptsCode: decision.acceptsCode)
    }

    enum LinkEvent: Sendable {
        case printed(String)
        case captured(String)
        case graceElapsed
        case exited
        case timedOut
    }

    /// Which link the flow shows. With a server callback the captured link
    /// (the CLI's localhost callback) needs no code; if only a printed link
    /// shows up, it is used after `grace`. With a client callback, the printed
    /// link and a pasted code. Nil when the CLI exits or times out first.
    static func decide(
        events: AsyncStream<LinkEvent>, sink: AsyncStream<LinkEvent>.Continuation,
        callback: ClaudeAuth.Callback, grace: Duration
    ) async -> (url: String, acceptsCode: Bool)? {
        var printed: String?
        var graceTimer: Task<Void, Never>?
        defer { graceTimer?.cancel() }
        for await event in events {
            switch event {
            case .printed(let link):
                if callback == .client { return (link, true) }
                if printed == nil {
                    printed = link
                    graceTimer = Task {
                        try? await Task.sleep(for: grace)
                        if !Task.isCancelled { sink.yield(.graceElapsed) }
                    }
                }
            case .captured(let link):
                if callback == .server { return (link, false) }
            case .graceElapsed:
                if let printed { return (printed, true) }
            case .exited, .timedOut:
                return nil
            }
        }
        return nil
    }

    /// Pass the one-time code to the flow's `claude auth login`. Accepted once.
    func submitCode(flowID: String, code raw: String) throws {
        guard var flow = flows[flowID] else { throw DaemonRPCError.applicationError(Self.unknownFlowMessage) }
        guard flow.acceptsCode else { throw DaemonRPCError.applicationError(Self.noCodeMessage) }
        guard !flow.codeSent else { throw DaemonRPCError.applicationError(ClaudeAuth.codeAlreadySentMessage) }
        guard let code = ClaudeAuth.signInCode(raw) else {
            throw DaemonRPCError.invalidParams(ClaudeAuth.badCodeMessage)
        }
        flow.codeSent = true
        flows[flowID] = flow
        do {
            try flow.child.writeStdin(Data((code + "\n").utf8))
        } catch {
            throw DaemonRPCError.applicationError(ClaudeAuth.loginFailedMessage)
        }
        log("Claude sign-in code passed to Claude Code for account \(flow.accountID)")
    }

    /// Stop a flow's whole process group. False when no such flow runs.
    @discardableResult
    func cancel(flowID: String) -> Bool {
        guard flows[flowID] != nil else { return false }
        flows[flowID]?.cancelled = true
        flows[flowID]?.child.terminateGroup()
        return true
    }

    private func expire(flowID: String) {
        guard flows[flowID] != nil else { return }
        flows[flowID]?.expired = true
        flows[flowID]?.child.terminateGroup()
    }

    /// The flow's CLI exited: report the change, then judge it by its exit code
    /// and `claude auth status`.
    private func flowEnded(flowID: String, exitCode: Int32) async {
        guard let flow = flows.removeValue(forKey: flowID) else { return }
        if flowByAccount[flow.accountID] == flowID { flowByAccount[flow.accountID] = nil }
        for task in flow.tasks { task.cancel() }
        // Leftover helpers in the group go too.
        flow.child.terminateGroup()
        try? FileManager.default.removeItem(at: flow.directory)
        invalidate()

        var state = "signed_in"
        var error: String?
        if flow.cancelled {
            state = "cancelled"
        } else if flow.expired {
            state = "expired"
            error = "Sign-in took longer than 10 minutes. Start sign-in again."
        } else if !flow.linkShown {
            state = "failed"
            error = ClaudeAuth.stoppedBeforeLinkMessage
        } else if exitCode != 0 {
            state = "failed"
            error = ClaudeAuth.loginFailedMessage
        } else {
            let check = await ClaudeCommand.run(
                executable: flow.claude, arguments: ["auth", "status", "--json"], environment: flow.environment,
                cwd: host.home, timeout: host.commandTimeout)
            let signedIn = check.exitCode.map { ClaudeAuth.authStatusSignedIn(exitCode: $0, stdout: check.stdout) }
                ?? false
            if !signedIn {
                state = "failed"
                error = ClaudeAuth.notSignedInAfterLoginMessage
            }
        }
        log("Claude sign-in for account \(flow.accountID) ended: \(state)")
        await notify(account: flow.accountID, state: state, flowID: flowID, error: error)
    }

    // MARK: - Sign-out

    /// `claude auth logout` for an account, then a fresh status check.
    func logout(accountID: String) async throws {
        let account = try account(accountID)
        guard let claude = host.findClaude() else { throw DaemonRPCError.applicationError(Self.notFoundProblem) }
        if let flowID = flowByAccount[accountID] { cancel(flowID: flowID) }
        let env = host.processEnvironment(account, host.loginEnv())
        let result = await ClaudeCommand.run(
            executable: claude, arguments: ["auth", "logout"], environment: env, cwd: host.home,
            timeout: host.commandTimeout)
        invalidate()
        refreshInBackground()
        let ok = result.exitCode == 0
        log("Claude sign-out for account \(accountID): \(ok ? "done" : "failed")")
        await notify(account: accountID, state: ok ? "signed_out" : "changed", flowID: nil, error: nil)
        if !ok { throw DaemonRPCError.applicationError(ClaudeAuth.logoutFailedMessage) }
    }

    /// Stop every running flow (crowd is shutting down), and return once each
    /// one's process group is gone, force-killed if it outlives the grace.
    func shutdown() async {
        for id in flows.keys { flows[id]?.cancelled = true }
        let children = flows.values.map(\.child)
        await withTaskGroup(of: Void.self) { group in
            for child in children { group.addTask { await child.stopGroup() } }
        }
    }

    var runningFlowCount: Int { flows.count }

    // MARK: - Helpers

    private func notify(account: String, state: String, flowID: String?, error: String?) async {
        var params: [String: JSONValue] = ["account": .string(account), "state": .string(state)]
        if let flowID { params["flow_id"] = .string(flowID) }
        if let error { params["error"] = .string(error) }
        let frame: JSONValue = .object([
            "jsonrpc": .string("2.0"), "method": .string(Self.pushMethod), "params": .object(params),
        ])
        guard let data = try? JSONEncoder().encode(frame), let text = String(data: data, encoding: .utf8) else {
            return
        }
        await push(text)
    }

    private func makeFlowDirectory() throws -> URL {
        let directory = host.tempRoot.appendingPathComponent("crow-claude-signin-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw DaemonRPCError.applicationError("Could not prepare Claude sign-in.")
        }
        return directory
    }

    /// A mode-0700 script that writes its first argument to `url.partial`, then
    /// renames it to `url`, so a reader never sees half a link.
    static func writeBrowserHelper(_ helper: URL, directory: URL) throws {
        let dir = directory.path
        guard !dir.contains("'") else { throw CocoaError(.fileWriteInvalidFileName) }
        let script = """
            #!/bin/sh
            printf '%s\\n' "$1" > '\(dir)/url.partial' && mv '\(dir)/url.partial' '\(dir)/url'

            """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
    }
}

/// Splits stdout into lines; a line longer than `cap` is cut (it can't be a
/// valid link anyway).
struct LineBuffer {
    let cap: Int
    private var pending = Data()

    init(cap: Int) { self.cap = cap }

    mutating func feed(_ chunk: Data) -> [String] {
        var lines: [String] = []
        for byte in chunk {
            if byte == UInt8(ascii: "\n") {
                lines.append(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
            } else if pending.count < cap {
                pending.append(byte)
            }
        }
        return lines
    }

    mutating func flush() -> String? {
        defer { pending.removeAll() }
        return pending.isEmpty ? nil : String(decoding: pending, as: UTF8.self)
    }
}
