import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// Notices an AWS sign-in and tells the session that waits for it (crow#2014).
///
/// **Crow never reads, stores or sends an AWS credential.** It runs `aws sts
/// get-caller-identity` and `aws sso login` unmodified, through
/// ``ClaudeChildProcess`` (its own process group, exactly the environment it is
/// given), and keeps only the account number and whether it worked. It opens no
/// file under `~/.aws`: it looks only at the modified times in
/// `~/.aws/sso/cache`. What the CLI printed, the sign-in link and the code never
/// reach a log line, and only the link and the code reach an RPC reply, to the
/// browser that started the sign-in.
///
/// - **Profiles** are the operator's: a name and the account it should reach,
///   added once in Settings. Crow runs no AWS command for any other profile.
/// - **Waits** come from `crow aws wait`: a session, a profile and the steps
///   that wait. One per session and profile. They are kept in
///   ``AWSSignInStore``, so a restart keeps them.
/// - **Asking** happens only while a session waits on the profile (when a
///   modified time changes, and once a minute, because AWS's credential daemon
///   keeps sign-ins out of that folder), when a session asks (`crow aws
///   check`, `crow aws wait`), and when a sign-in Crow started ends.
/// - **Telling**: once the account matches, each session waiting on the
///   profile gets one message, sent as a child notice is, when nothing holds
///   the session. The profile is asked again every minute meanwhile, so a
///   message held for an hour isn't sent about a sign-in that has ended.
/// - **Signing in** is one flow per profile; starting another replaces it.
@MainActor
final class AWSSignInService {
    /// What the service reads from and runs on the host. Tests inject a fake
    /// `aws` and a temporary folder (ADR 0012).
    struct Host: Sendable {
        var findAWS: @Sendable () -> String?
        /// The login-shell environment.
        var loginEnv: @Sendable () -> [String: String]
        var home: String
        /// Where the AWS CLI keeps SSO sign-ins. Only its modified times are read.
        var ssoCache: URL
        var askTimeout: Duration = .seconds(20)
        /// How long a sign-in may take to show its link.
        var linkTimeout: Duration = .seconds(45)
        /// How long to wait, once the link is there, for the code that follows it.
        var codeGrace: Duration = .milliseconds(500)
        var flowLifetime: Duration = AWSSignIn.flowLifetime

        static func live() -> Host {
            let home = FileManager.default.homeDirectoryForCurrentUser
            return Host(
                findAWS: { ShellEnvironment.shared.findExecutable("aws") },
                loginEnv: { ShellEnvironment.shared.env },
                home: home.path,
                ssoCache: home.appendingPathComponent(".aws/sso/cache", isDirectory: true))
        }
    }

    struct LoginStart: Sendable, Equatable {
        var flowID: String
        var link: String
        var code: String?
    }

    /// How often a waited-on profile is asked with nothing to prompt it.
    static let askInterval: TimeInterval = 60
    /// A changed modified time is looked into at most this often: one sign-in
    /// writes several files.
    static let changeInterval: TimeInterval = 5
    /// The longest a message that didn't go waits for its next try.
    static let maxRetryDelay: TimeInterval = 300

    /// The last answer about one profile.
    private struct Asked {
        var answer: AWSSignIn.Answer
        var at: Date
        /// The cache's modified times just before the ask.
        var modified: [String: Date]
    }

    private struct Flow {
        var profile: String
        var mode: AWSSignIn.Mode
        var child: ClaudeChildProcess
        var output: LoginTranscript
        /// Why Crow stopped it, when it did.
        var stopped: AWSSignIn.LoginProblem?
        /// Another sign-in took its place: its end is no news.
        var replaced = false
        var expiry: Task<Void, Never>?
    }

    private struct WaitKey: Hashable {
        var session: UUID
        var profile: String
        init(_ wait: AWSSignInWait) {
            session = wait.sessionID
            profile = wait.profile
        }
    }

    private let appState: AppState
    private let router: AgentInputRouter
    private let readiness: @MainActor (UUID) -> ChildNoticeController.Readiness
    private let store: AWSSignInStore
    private let host: Host
    private let changed: @Sendable () async -> Void
    private let log: @MainActor (String) -> Void
    private let now: @MainActor () -> Date

    private var contents: AWSSignInStore.Contents
    private var asked: [String: Asked] = [:]
    private var asking: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var flows: [String: Flow] = [:]
    private var flowByProfile: [String: String] = [:]
    /// Why the last sign-in to a profile ended without signing in.
    private var loginProblems: [String: AWSSignIn.LoginProblem] = [:]
    private var sending: Set<WaitKey> = []
    private var failures: [WaitKey: (count: Int, retryAt: Date)] = [:]
    private var heldLogged: [WaitKey: String] = [:]
    private var loop: Task<Void, Never>?

    init(
        appState: AppState, router: AgentInputRouter,
        readiness: @escaping @MainActor (UUID) -> ChildNoticeController.Readiness,
        store: AWSSignInStore = AWSSignInStore(), host: Host,
        changed: @escaping @Sendable () async -> Void = {},
        log: @escaping @MainActor (String) -> Void = { CrowLog.info($0) },
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.appState = appState
        self.router = router
        self.readiness = readiness
        self.store = store
        self.host = host
        self.changed = changed
        self.log = log
        self.now = now
        self.contents = store.load(log: log)
    }

    var profiles: [AWSProfile] { contents.profiles }
    var waits: [AWSSignInWait] { contents.waits }
    var runningFlowCount: Int { flows.count }

    private func profile(_ name: String) -> AWSProfile? { contents.profiles.first { $0.name == name } }

    func standing(_ name: String) -> AWSSignIn.Standing {
        guard let profile = profile(name) else { return .notAdded }
        return .init(answer: asked[name]?.answer, expected: profile.account)
    }

    /// Change what is stored, on disk first: a change that couldn't be saved
    /// isn't made.
    private func update(_ change: (inout AWSSignInStore.Contents) -> Void) throws {
        var next = contents
        change(&next)
        guard next != contents else { return }
        do {
            try store.save(next)
        } catch {
            throw DaemonRPCError.applicationError("Crow couldn't save this: \(error.localizedDescription)")
        }
        contents = next
        announce()
    }

    private func announce() { Task { [changed] in await changed() } }

    // MARK: - Profiles

    func setProfile(name rawName: String, account rawAccount: String) throws {
        guard let name = AWSSignIn.profileName(rawName) else {
            throw DaemonRPCError.invalidParams(AWSSignIn.badProfileMessage)
        }
        guard let account = AWSSignIn.accountNumber(rawAccount) else {
            throw DaemonRPCError.invalidParams(AWSSignIn.badAccountMessage)
        }
        let added = AWSProfile(name: name, account: account)
        try update { contents in
            if let index = contents.profiles.firstIndex(where: { $0.name == name }) {
                contents.profiles[index] = added
            } else {
                contents.profiles.append(added)
            }
        }
    }

    /// False when there is no such profile. A session still waiting on it
    /// keeps waiting: its Inbox card says the profile isn't added.
    func removeProfile(name: String) throws -> Bool {
        guard profile(name) != nil else { return false }
        try update { $0.profiles.removeAll { $0.name == name } }
        if let flow = flowByProfile[name] { stop(flow, .cancelled) }
        asked[name] = nil
        loginProblems[name] = nil
        return true
    }

    // MARK: - Waits

    /// Ask now, and record that the session waits unless the profile is
    /// signed in to the expected account already. Returns whether it waits.
    func wait(sessionID: UUID, profile rawProfile: String, steps rawSteps: [String]) async throws -> Bool {
        guard let name = AWSSignIn.profileName(rawProfile) else {
            throw DaemonRPCError.invalidParams(AWSSignIn.badProfileMessage)
        }
        guard let steps = AWSSignIn.steps(rawSteps) else {
            throw DaemonRPCError.invalidParams(AWSSignIn.badStepsMessage)
        }
        guard Self.waiter(appState.sessions.first { $0.id == sessionID }) else {
            throw DaemonRPCError.applicationError("No open session \(sessionID.uuidString)")
        }
        await ask(name)
        if standing(name) == .signedIn {
            _ = try cancelWait(sessionID: sessionID, profile: name)
            return false
        }
        try update { contents in
            if let index = contents.waits.firstIndex(where: { $0.sessionID == sessionID && $0.profile == name }) {
                let added = steps.filter { !contents.waits[index].steps.contains($0) }
                guard !added.isEmpty else { return }
                contents.waits[index].steps += added
                contents.waits[index].messageID = UUID()
            } else {
                contents.waits.append(AWSSignInWait(
                    sessionID: sessionID, profile: name, steps: steps, since: Date(
                        timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))))
            }
        }
        log("[aws-sign-in] session \(sessionID.uuidString) waits on profile \(name) (\(standing(name).state))")
        return true
    }

    /// Withdraw a session's waits, on one profile or on all. Returns the
    /// profiles it no longer waits on.
    func cancelWait(sessionID: UUID, profile: String?) throws -> [String] {
        let gone = contents.waits.filter { $0.sessionID == sessionID && (profile == nil || $0.profile == profile) }
        guard !gone.isEmpty else { return [] }
        try update { $0.waits.removeAll { gone.contains($0) } }
        gone.forEach { forget(WaitKey($0)) }
        return gone.map(\.profile)
    }

    /// Whether a session can wait: it exists and is neither archived nor completed.
    private static func waiter(_ session: Session?) -> Bool {
        guard let session else { return false }
        return session.status != .archived && session.status != .completed
    }

    private func forget(_ key: WaitKey) {
        failures[key] = nil
        heldLogged[key] = nil
    }

    private func pruneWaits() {
        let gone = contents.waits.filter { wait in !Self.waiter(appState.sessions.first { $0.id == wait.sessionID }) }
        guard !gone.isEmpty else { return }
        do { try update { $0.waits.removeAll { gone.contains($0) } } } catch { return }
        for wait in gone {
            forget(WaitKey(wait))
            log("[aws-sign-in] dropped the wait of session \(wait.sessionID.uuidString): it is gone, archived or completed")
        }
    }

    // MARK: - Asking

    /// `crow aws check`: ask about one profile now.
    func check(profile rawProfile: String) async throws -> String {
        guard let name = AWSSignIn.profileName(rawProfile) else {
            throw DaemonRPCError.invalidParams(AWSSignIn.badProfileMessage)
        }
        await ask(name)
        return name
    }

    /// Ask the AWS CLI about an added profile, joining an ask on its way.
    /// `fresh` waits that one out and asks again: it may have started before
    /// the sign-in it should see.
    private func ask(_ name: String, fresh: Bool = false) async {
        if let running = asking[name] {
            await running.task.value
            if !fresh { return }
        }
        // Another caller may have started one meanwhile: that one is fresh.
        if let running = asking[name] { return await running.task.value }
        guard profile(name) != nil else { return }
        await startAsk(name).value
    }

    @discardableResult
    private func startAsk(_ name: String) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { [host] in
            let (answer, modified) = await Self.runAsk(name, host: host)
            self.finishAsk(name, id: id, answer: answer, modified: modified)
        }
        asking[name] = (id, task)
        return task
    }

    private func finishAsk(_ name: String, id: UUID, answer: AWSSignIn.Answer, modified: [String: Date]) {
        if asking[name]?.id == id { asking[name] = nil }
        // Removed while the CLI ran: nothing is kept about it.
        guard profile(name) != nil else { return }
        let before = standing(name)
        asked[name] = Asked(answer: answer, at: now(), modified: modified)
        let after = standing(name)
        if after == .signedIn { loginProblems[name] = nil }
        guard after != before else { return }
        log("[aws-sign-in] profile \(name): \(after.state)")
        announce()
    }

    /// Run the ask off the main actor. The CLI's output stays in here.
    private nonisolated static func runAsk(_ name: String, host: Host) async -> (AWSSignIn.Answer, [String: Date]) {
        let modified = modifiedTimes(in: host.ssoCache)
        guard let aws = host.findAWS() else { return (.noCLI, modified) }
        let result = await ClaudeCommand.run(
            executable: aws, arguments: AWSSignIn.askArguments(profile: name),
            environment: AWSSignIn.environment(host.loginEnv()), cwd: host.home, timeout: host.askTimeout,
            mergeStderr: true)
        return (
            AWSSignIn.answer(exitCode: result.exitCode, timedOut: result.timedOut, output: result.stdout), modified)
    }

    /// When each file in the CLI's sign-in cache was last written. Reads the
    /// folder's listing, never a file.
    nonisolated static func modifiedTimes(in folder: URL) -> [String: Date] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.reduce(into: [:]) { times, file in
            times[file.lastPathComponent] =
                (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
    }

    // MARK: - The loop

    func start(every interval: Duration = .seconds(2)) {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                // Not waited for: a slow `aws` or runner holds up nothing else.
                await self.tick()
            }
        }
    }

    /// One pass: ask about each waited-on profile that is due, and send the
    /// messages that can go. Returns the work it started.
    @discardableResult
    func tick() async -> [Task<Void, Never>] {
        pruneWaits()
        let waited = Set(contents.waits.map(\.profile)).filter { profile($0) != nil }
        guard !waited.isEmpty else { return [] }
        let folder = host.ssoCache
        let modified = await Task.detached { Self.modifiedTimes(in: folder) }.value
        var work: [Task<Void, Never>] = []
        for name in waited.sorted() where asking[name] == nil && profile(name) != nil {
            guard isDue(name, modified: modified) else { continue }
            work.append(startAsk(name))
        }
        return work + sendMessages()
    }

    private func isDue(_ name: String, modified: [String: Date]) -> Bool {
        guard let last = asked[name] else { return true }
        let elapsed = now().timeIntervalSince(last.at)
        // Below zero: the clock was set back.
        if elapsed < 0 || elapsed >= Self.askInterval { return true }
        return modified != last.modified && elapsed >= Self.changeInterval
    }

    // MARK: - Telling the sessions

    /// Start a message to each session whose profile is signed in to the
    /// expected account and which nothing holds. A profile being asked waits
    /// for that answer: the last one may be from before this Mac slept.
    private func sendMessages() -> [Task<Void, Never>] {
        contents.waits
            .filter {
                standing($0.profile) == .signedIn && asking[$0.profile] == nil && !sending.contains(WaitKey($0))
            }
            .compactMap { wait in
                let key = WaitKey(wait)
                if let retry = failures[key]?.retryAt, now() < retry { return nil }
                switch readiness(wait.sessionID) {
                case .drop:
                    return nil // The next pass prunes it.
                case .hold(let why):
                    noteHeld(key, why)
                    return nil
                case .ready:
                    heldLogged[key] = nil
                    sending.insert(key)
                    return Task { await self.send(wait) }
                }
            }
    }

    private func send(_ wait: AWSSignInWait) async {
        let key = WaitKey(wait)
        defer { sending.remove(key) }
        do {
            try await router.deliver(
                sessionID: wait.sessionID, text: AWSSignIn.notice(profile: wait.profile, steps: wait.steps),
                mode: .queue, origin: .awsSignIn, commandID: wait.messageID)
        } catch {
            sendFailed(wait, error)
            return
        }
        forget(key)
        // Steps added while it went keep waiting, without the ones just told.
        var next = contents
        next.waits.removeAll { WaitKey($0) == key && $0.steps.allSatisfy(wait.steps.contains) }
        for index in next.waits.indices where WaitKey(next.waits[index]) == key {
            next.waits[index].steps.removeAll(where: wait.steps.contains)
        }
        // In memory even if the disk refuses: it was sent, and mustn't go twice.
        contents = next
        do { try store.save(next) } catch {
            log("[aws-sign-in] couldn't save that session \(wait.sessionID.uuidString) was told: \(error.localizedDescription)")
        }
        log("[aws-sign-in] told session \(wait.sessionID.uuidString) that profile \(wait.profile) is signed in "
            + "(\(wait.steps.count) step\(wait.steps.count == 1 ? "" : "s"))")
        announce()
    }

    private func sendFailed(_ wait: AWSSignInWait, _ error: Error) {
        let key = WaitKey(wait)
        switch error {
        case AgentInputError.requestPending, AgentInputError.runnerDetached:
            // A hold that came up between the check and the send: it clears on its own.
            noteHeld(key, error.localizedDescription)
            return
        case AgentInputError.runtimeRefused:
            // The runner keeps its refusal for the id: the next try needs a new one.
            if let index = contents.waits.firstIndex(where: { WaitKey($0) == key && $0.messageID == wait.messageID }) {
                contents.waits[index].messageID = UUID()
                try? store.save(contents)
            }
        default:
            break
        }
        let count = (failures[key]?.count ?? 0) + 1
        failures[key] = (count, now().addingTimeInterval(min(Double(30 * count), Self.maxRetryDelay)))
        log("[aws-sign-in] not delivered to \(wait.sessionID.uuidString) (attempt \(count)): \(error.localizedDescription)")
    }

    private func noteHeld(_ key: WaitKey, _ why: String) {
        guard heldLogged[key] != why else { return }
        heldLogged[key] = why
        log("[aws-sign-in] holding the message for \(key.session.uuidString): \(why)")
    }

    // MARK: - Signing in

    /// Start `aws sso login` for an added profile and wait for its link.
    func startLogin(profile name: String, mode: AWSSignIn.Mode) async throws -> LoginStart {
        guard profile(name) != nil else {
            throw DaemonRPCError.applicationError(AWSSignIn.Standing.notAdded.message(profile: name, expected: nil))
        }
        let host = self.host
        let (aws, env) = await Task.detached { (host.findAWS(), AWSSignIn.environment(host.loginEnv())) }.value
        guard let aws else {
            loginProblems[name] = .noCLI
            announce()
            throw DaemonRPCError.applicationError(AWSSignIn.noCLIMessage)
        }
        guard profile(name) != nil else { throw DaemonRPCError.applicationError("That profile was just removed.") }
        if let previous = flowByProfile[name] {
            flows[previous]?.replaced = true
            stop(previous, .cancelled)
        }
        let child: ClaudeChildProcess
        do {
            child = try ClaudeChildProcess.start(
                executable: aws, arguments: AWSSignIn.loginArguments(profile: name, mode: mode), environment: env,
                cwd: host.home, mergeStderr: true)
        } catch {
            throw DaemonRPCError.applicationError(AWSSignIn.LoginProblem.failed.message(profile: name))
        }
        child.closeStdin()

        let flowID = UUID().uuidString.lowercased()
        let (events, sink) = AsyncStream<LoginEvent>.makeStream()
        let output = LoginTranscript()
        let reader = Task.detached {
            var lines = LineBuffer(cap: ClaudeAuth.outputCap)
            for await chunk in child.stdout {
                for line in lines.feed(chunk) {
                    output.add(line)
                    sink.yield(.line(line))
                }
            }
            if let rest = lines.flush() {
                output.add(rest)
                sink.yield(.line(rest))
            }
        }
        let expiry = Task { [weak self] in
            try? await Task.sleep(for: host.flowLifetime)
            guard !Task.isCancelled else { return }
            self?.stop(flowID, .timedOut)
        }
        flows[flowID] = Flow(profile: name, mode: mode, child: child, output: output, expiry: expiry)
        flowByProfile[name] = flowID
        loginProblems[name] = nil
        log("[aws-sign-in] sign-in started for profile \(name) (\(mode.rawValue))")
        announce()
        // The one that ends the flow, however the CLI does.
        Task.detached { [weak self] in
            let code = await child.waitForExit()
            // Its last words, unless a browser it started holds the pipe open.
            let cutoff = Task {
                try await Task.sleep(for: .seconds(1))
                reader.cancel()
            }
            await reader.value
            cutoff.cancel()
            await self?.flowEnded(flowID, exitCode: code)
            sink.yield(.ended)
        }

        let shown = await Self.link(from: events, sink: sink, timeout: host.linkTimeout, grace: host.codeGrace)
        guard let shown, let link = shown.best, flows[flowID] != nil, flows[flowID]?.stopped == nil else {
            stop(flowID, .noLink)
            // Ended already: its reason is kept, unless another sign-in took its place.
            let problem = flows[flowID]?.stopped ?? loginProblems[name]
                ?? (flowByProfile[name] == nil ? .noLink : .cancelled)
            throw DaemonRPCError.applicationError(problem.message(profile: name))
        }
        return LoginStart(flowID: flowID, link: link, code: shown.code)
    }

    private enum LoginEvent: Sendable {
        case line(String)
        case graceOver
        case ended
        case timedOut
    }

    /// The link and code the CLI prints: as soon as both are there with the
    /// filled-in link, or `grace` after the link. Nil when it ends or runs
    /// out of time first.
    private nonisolated static func link(
        from events: AsyncStream<LoginEvent>, sink: AsyncStream<LoginEvent>.Continuation, timeout: Duration,
        grace: Duration
    ) async -> AWSSignIn.LoginOutput? {
        var output = AWSSignIn.LoginOutput()
        var graceTimer: Task<Void, Never>?
        let timer = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { sink.yield(.timedOut) }
        }
        defer {
            timer.cancel()
            graceTimer?.cancel()
        }
        for await event in events {
            switch event {
            case .line(let line):
                output.read(line)
                if output.isComplete { return output }
                if output.link != nil, graceTimer == nil {
                    graceTimer = Task {
                        try? await Task.sleep(for: grace)
                        if !Task.isCancelled { sink.yield(.graceOver) }
                    }
                }
            case .graceOver:
                return output
            case .ended, .timedOut:
                return nil
            }
        }
        return nil
    }

    /// Stop a sign-in's whole process group. False when no such one runs.
    @discardableResult
    func cancelLogin(flowID: String) -> Bool {
        guard flows[flowID] != nil else { return false }
        stop(flowID, .cancelled)
        return true
    }

    private func stop(_ flowID: String, _ why: AWSSignIn.LoginProblem) {
        guard flows[flowID] != nil, flows[flowID]?.stopped == nil else { return }
        flows[flowID]?.stopped = why
        flows[flowID]?.child.terminateGroup()
    }

    private func flowEnded(_ flowID: String, exitCode: Int32) {
        guard let flow = flows.removeValue(forKey: flowID) else { return }
        if flowByProfile[flow.profile] == flowID { flowByProfile[flow.profile] = nil }
        flow.expiry?.cancel()
        guard !flow.replaced else { return }
        // A sign-in that finished just as it was stopped still counts: the
        // ask below settles it, and a match clears the problem.
        let problem: AWSSignIn.LoginProblem? = exitCode == 0
            ? nil : flow.stopped ?? .init(output: flow.output.text)
        log("[aws-sign-in] sign-in for profile \(flow.profile) ended: \(problem.map { "\($0)" } ?? "finished")")
        guard profile(flow.profile) != nil else { return }
        loginProblems[flow.profile] = problem
        announce()
        guard problem == nil else { return }
        Task {
            await self.ask(flow.profile, fresh: true)
            _ = self.sendMessages()
        }
    }

    /// Stop every running sign-in (crowd is shutting down), and return once
    /// each one's process group is gone.
    func shutdown() async {
        loop?.cancel()
        for id in flows.keys { flows[id]?.replaced = true }
        let children = flows.values.map(\.child)
        await withTaskGroup(of: Void.self) { group in
            for child in children { group.addTask { await child.stopGroup() } }
        }
    }

    // MARK: - JSON

    /// Where one profile stands, for `crow aws check` and `crow aws wait`.
    func standingJSON(_ name: String) -> [String: JSONValue] {
        let standing = standing(name)
        let expected = profile(name)?.account
        return [
            "profile": .string(name),
            "state": .string(standing.state),
            "signed_in": .bool(standing == .signedIn),
            "expected_account": expected.map { .string($0) } ?? .null,
            "found_account": standing.foundAccount.map { .string($0) } ?? .null,
            "message": .string(standing.message(profile: name, expected: expected)),
        ]
    }

    /// `get-aws-sign-in`: the profiles and every wait. Runs no AWS command.
    func statusJSON() -> [String: JSONValue] {
        [
            "profiles": .array(contents.profiles.map { profile in
                .object(["name": .string(profile.name), "account": .string(profile.account)])
            }),
            "waits": .array(contents.waits.map { wait in
                .object(standingJSON(wait.profile).merging(sessionJSON(wait)) { $1 })
            }),
        ]
    }

    private func sessionJSON(_ wait: AWSSignInWait) -> [String: JSONValue] {
        let name = appState.sessions.first { $0.id == wait.sessionID }?.name
        return [
            "session_id": .string(wait.sessionID.uuidString),
            "session_name": name.map { .string($0) } ?? .null,
            "steps": .array(wait.steps.map { .string($0) }),
            "since": .string(SharedISO8601.plain.string(from: wait.since)),
        ]
    }

    /// `list-sessions`' `aws_waits`, what the Inbox shows: one entry per
    /// profile that sessions wait on and that isn't signed in to the expected
    /// account, with the sign-in that runs for it and why the last one failed.
    func inboxJSON() -> JSONValue {
        var order: [String] = []
        for wait in contents.waits.sorted(by: { $0.since < $1.since }) where !order.contains(wait.profile) {
            order.append(wait.profile)
        }
        return .array(order.filter { standing($0) != .signedIn }.map { name in
            let waits = contents.waits.filter { $0.profile == name }.sorted { $0.since < $1.since }
            var entry = standingJSON(name)
            entry["since"] = .string(SharedISO8601.plain.string(from: waits[0].since))
            entry["sessions"] = .array(waits.map { .object(sessionJSON($0)) })
            entry["signing_in"] = flowByProfile[name].flatMap { id in
                flows[id].map { .object(["flow_id": .string(id), "mode": .string($0.mode.rawValue)]) }
            } ?? .null
            entry["sign_in_error"] = loginProblems[name].map { .string($0.message(profile: name)) } ?? .null
            return .object(entry)
        })
    }
}

/// What one `aws sso login` printed, kept in memory to say why it failed and
/// dropped with its flow. It holds the link and the code: never logged.
final class LoginTranscript: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var size = 0

    func add(_ line: String) {
        lock.withLock {
            guard size < ClaudeAuth.outputCap else { return }
            size += line.utf8.count
            lines.append(line)
        }
    }

    var text: String { lock.withLock { lines.joined(separator: "\n") } }
}
