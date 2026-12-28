#if os(macOS)
import CrowCore
import CrowEngine
import CrowIPC
import Foundation
import Testing

@testable import CrowDaemon

/// Noticing an AWS sign-in (crow#2014), against a fake `aws` script, a fake
/// runner and a temporary folder that stands in for `~/.aws/sso/cache`. No
/// real AWS CLI, no network, and nothing here reads the real `~/.aws`
/// (ADR 0012).
@Suite("AWSSignInService", .serialized)
@MainActor
struct AWSSignInServiceTests {
    static let account = "111122223333"
    static let otherAccount = "444455556666"
    static let link = "https://device.sso.us-east-1.amazonaws.com/"
    static let code = "WXYZ-TEST"
    static let filled = "https://device.sso.us-east-1.amazonaws.com/?user_code=WXYZ-TEST"
    static let arn = "arn:aws:sts::111122223333:assumed-role/Fake/someone"
    static let token = "FAKE-CACHE-TOKEN"

    /// The fake `aws`. `$FAKE_DIR/account` is the account it is signed in to;
    /// without it, it is signed out. `$FAKE_DIR/ask` and `$FAKE_DIR/login`
    /// pick how each command behaves.
    static let fakeAWS = #"""
        #!/bin/sh
        dir="$FAKE_DIR"
        echo "$*" >> "$dir/calls"
        env > "$dir/env"
        case "$1 $2" in
        "sts get-caller-identity")
          echo ask >> "$dir/asks"
          case "$(cat "$dir/ask" 2>/dev/null)" in
          missing) echo "The config profile (x) could not be found" >&2; exit 255 ;;
          slow) sleep 30 ;;
          odd) echo "An error occurred (AccessDenied): arn:aws:sts::111122223333:assumed-role/Fake/someone" >&2; exit 254 ;;
          gated) while [ ! -f "$dir/open" ]; do sleep 0.02; done ;;
          esac
          if [ -f "$dir/account" ]; then cat "$dir/account"; exit 0; fi
          echo "Error when retrieving token from sso: Token has expired and refresh failed" >&2
          exit 255 ;;
        "sso login")
          case "$(cat "$dir/login" 2>/dev/null)" in
          nosso) echo "Missing the following required SSO configuration values: sso_start_url. To make sure this profile is properly configured to use SSO, please run: aws configure sso" >&2; exit 255 ;;
          old) echo "Unknown options: --use-device-code" >&2; exit 252 ;;
          silent) while :; do sleep 0.1; done ;;
          browser)
            echo "Attempting to open your default browser."
            echo "If the browser does not open, open the following URL:"
            echo
            echo "https://oidc.us-east-1.amazonaws.com/authorize?state=abc" ;;
          evil) echo "https://amazonaws.com.evil.test/?user_code=AAAA-BBBB"; echo "http://device.sso.us-east-1.amazonaws.com/" ;;
          *)
            echo "Browser will not be automatically opened."
            echo "Please visit the following URL:"
            echo
            echo "https://device.sso.us-east-1.amazonaws.com/"
            echo
            echo "Then enter the code:"
            echo
            echo "WXYZ-TEST"
            echo
            echo "Alternatively, you may visit the following URL which will autofill the code upon loading:"
            echo "https://device.sso.us-east-1.amazonaws.com/?user_code=WXYZ-TEST" ;;
          esac
          echo $$ > "$dir/login.pid"
          while [ ! -f "$dir/approved" ]; do sleep 0.02; done
          if [ -f "$dir/expired" ]; then echo "The pending authorization to retrieve an SSO token has expired." >&2; exit 255; fi
          rm -f "$dir/approved"
          [ -f "$dir/reaches" ] && cp "$dir/reaches" "$dir/account"
          echo "Successfully logged into Start URL: https://example.test"
          exit 0 ;;
        esac
        exit 3
        """#

    /// The runner as the input route sees it: always attached, busy or not,
    /// and every message it was sent.
    final class FakeRunner: AgentRuntimeControl, @unchecked Sendable {
        struct Sent: Equatable {
            var session: UUID
            var text: String
            var mode: AgentRuntimeSendMode
            var commandID: UUID
        }

        private let lock = NSLock()
        private var _sent: [Sent] = []
        private var _turn = "idle"
        private var _failure: AgentRuntimeError?
        private var _refusing = false
        private var _attempts: [UUID] = []

        var sent: [Sent] { lock.withLock { _sent } }
        var attempts: [UUID] { lock.withLock { _attempts } }
        var turn: String {
            get { lock.withLock { _turn } }
            set { lock.withLock { _turn = newValue } }
        }
        /// While true, every send is refused, as by a runner that shuts down.
        var refusing: Bool {
            get { lock.withLock { _refusing } }
            set { lock.withLock { _refusing = newValue } }
        }
        /// The next send fails with this.
        func failNext(_ error: AgentRuntimeError) { lock.withLock { _failure = error } }

        func start(session: UUID) async throws -> AgentRunnerInfo { runnerInfo(session: session) }
        func send(
            session: UUID, content: [AgentRuntimeContentBlock], attachments: [AgentRuntimeAttachment], commandID: UUID,
            mode: AgentRuntimeSendMode
        ) async throws {
            let text = content.compactMap { block -> String? in
                if case .text(let text) = block { return text }
                return nil
            }.joined()
            let failure = lock.withLock { () -> AgentRuntimeError? in
                _attempts.append(commandID)
                if _refusing { return .runnerFailed("it is shutting down") }
                defer { _failure = nil }
                if _failure == nil {
                    _sent.append(Sent(session: session, text: text, mode: mode, commandID: commandID))
                }
                return _failure
            }
            if let failure { throw failure }
        }
        func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws {}
        func interrupt(session: UUID, commandID: String) async throws {}
        func forceStop(session: UUID, commandID: String) async throws {}
        func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
            -> AgentOptionsReceipt { AgentOptionsReceipt(applied: .now) }
        func catalog(session: UUID) async throws -> AgentRuntimeCatalog { throw AgentRuntimeError.notRunning }
        func cachedCatalog(session: UUID) -> AgentRuntimeCatalog? { nil }
        func stop(session: UUID, reason: String) async throws {}
        func status(session: UUID) async -> AgentRunnerInfo { runnerInfo(session: session) }
        func runnerInfo(session: UUID) -> AgentRunnerInfo {
            AgentRunnerInfo(state: .running, runnerID: "runner-1", connected: true, turnState: turn)
        }
    }

    /// One test's sandbox: a folder with the fake `aws`, a session on a fake
    /// runner, a clock that moves only when told, and what was logged.
    @MainActor
    final class Rig {
        let dir: URL
        let cache: URL
        let appState = AppState()
        let runner = FakeRunner()
        let session: Session
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        var logged: [String] = []
        var hasAWS = true
        var askTimeout: Duration = .seconds(20)
        var linkTimeout: Duration = .seconds(30)
        var flowLifetime: Duration = .seconds(60)
        /// What the login shell exports, on top of what the script needs.
        var shell: [String: String] = [:]

        init() throws {
            dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("crow-aws-sign-in-\(UUID().uuidString)", isDirectory: true)
            cache = dir.appendingPathComponent("cache", isDirectory: true)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            let aws = dir.appendingPathComponent("aws")
            try Data(AWSSignInServiceTests.fakeAWS.utf8).write(to: aws)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: aws.path)
            session = Session(name: "release", agentRuntime: .sdk)
            appState.sessions = [session]
        }

        var storeURL: URL { dir.appendingPathComponent("support/aws-sign-in.json") }

        /// A new service over the same folder and stored file: also what a
        /// crowd restart leaves.
        func service() -> AWSSignInService {
            let aws = dir.appendingPathComponent("aws").path
            let found: String? = hasAWS ? aws : nil
            let env = ["PATH": "/usr/bin:/bin", "HOME": dir.path, "FAKE_DIR": dir.path].merging(shell) { $1 }
            let host = AWSSignInService.Host(
                findAWS: { found }, loginEnv: { env }, home: dir.path, ssoCache: cache, askTimeout: askTimeout,
                linkTimeout: linkTimeout, codeGrace: .seconds(1), flowLifetime: flowLifetime)
            let router = AgentInputRouter(appState: appState, runtime: runner)
            let notices = ChildNoticeController(appState: appState, router: router)
            return AWSSignInService(
                appState: appState, router: router, readiness: { notices.readiness(parentID: $0) },
                store: AWSSignInStore(url: storeURL), host: host,
                log: { [weak self] in self?.logged.append($0) },
                now: { [weak self] in self?.clock ?? Date() })
        }

        func read(_ name: String) -> String? {
            try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
        }
        func write(_ name: String, _ text: String = "") throws {
            try Data(text.utf8).write(to: dir.appendingPathComponent(name))
        }
        func remove(_ name: String) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }

        var calls: [String] { (read("calls") ?? "").split(separator: "\n").map(String.init) }
        var asks: Int { (read("asks") ?? "").split(separator: "\n").count }

        deinit { try? FileManager.default.removeItem(at: dir) }
    }

    static func pass(_ service: AWSSignInService) async {
        for task in await service.tick() { await task.value }
    }

    /// Ask, then send: a pass sends nothing for a profile it has just started asking about.
    static func passes(_ service: AWSSignInService) async {
        await pass(service)
        await pass(service)
    }

    static func until(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("timed out waiting for \(what)")
        throw CancellationError()
    }

    static func failure(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    /// The notice as a runner gets it: the newline that submits it in a
    /// terminal is taken off for the SDK route.
    static func notice(_ profile: String, _ steps: [String]) -> String {
        AWSSignIn.notice(profile: profile, steps: steps).trimmingCharacters(in: .newlines)
    }

    static func card(_ service: AWSSignInService) -> [String: JSONValue]? {
        service.inboxJSON().arrayValue?.first?.objectValue
    }

    static func text(_ value: JSONValue) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    // MARK: - Before a profile is added

    @Test("Until the operator adds the profile, Crow runs no aws command, and the wait says why")
    func notAdded() async throws {
        let rig = try Rig()
        let service = rig.service()
        #expect(try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["read the logs"]))
        _ = try await service.check(profile: "demo")
        await Self.passes(service)
        #expect(await Self.failure { _ = try await service.startLogin(profile: "demo", mode: .device) } != nil)
        #expect(rig.calls.isEmpty)
        #expect(Self.card(service)?["state"] == .string("not_added"))

        // Adding it starts the asking.
        try service.setProfile(name: "demo", account: Self.account)
        await Self.pass(service)
        #expect(rig.calls == ["sts get-caller-identity --profile demo --query Account --output text"])
        #expect(Self.card(service)?["state"] == .string("signed_out"))
    }

    @Test("A profile takes a 12-digit account; setting it again replaces the account; removing it stops the asking")
    func profiles() async throws {
        let rig = try Rig()
        let service = rig.service()
        #expect(await Self.failure { try service.setProfile(name: "demo", account: "123") } != nil)
        #expect(await Self.failure { try service.setProfile(name: "--debug", account: Self.account) } != nil)
        try service.setProfile(name: "demo", account: "4444-5555-6666")
        try service.setProfile(name: "demo", account: Self.account)
        #expect(service.profiles == [AWSProfile(name: "demo", account: Self.account)])
        #expect(try rig.service().profiles == service.profiles)

        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        #expect(rig.asks == 1)
        #expect(try service.removeProfile(name: "demo"))
        #expect(try !service.removeProfile(name: "demo"))
        rig.clock += 120
        await Self.passes(service)
        #expect(rig.asks == 1)
        #expect(Self.card(service)?["state"] == .string("not_added"))
        // The stored file is the operator's alone.
        let mode = try FileManager.default.attributesOfItem(atPath: rig.storeURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    // MARK: - Waiting

    @Test("A sign-in made anywhere is noticed, and the session gets one message naming its steps, across restarts")
    func noticed() async throws {
        let rig = try Rig()
        var service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        #expect(try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["read the logs"]))
        #expect(try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["read the logs", "roll out"]))
        await Self.passes(service)
        #expect(rig.runner.sent.isEmpty)

        // A crowd restart keeps the wait.
        service = rig.service()
        #expect(service.waits.map(\.steps) == [["read the logs", "roll out"]])
        try rig.write("account", Self.account)
        await Self.passes(service)
        let sent = try #require(rig.runner.sent.first)
        #expect(sent.session == rig.session.id && sent.mode == .queue)
        #expect(sent.text == Self.notice("demo", ["read the logs", "roll out"]))
        #expect(service.waits.isEmpty && Self.card(service) == nil)

        // Nothing waits: no second message and no more asking, restarted or not.
        let asks = rig.asks
        for later in [service, rig.service()] {
            rig.clock += 300
            await Self.passes(later)
        }
        #expect(rig.runner.sent.count == 1 && rig.asks == asks)
    }

    @Test("Already signed in: nothing waits, and no message follows")
    func alreadySignedIn() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        try rig.write("account", Self.account)
        #expect(try await !service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"]))
        await Self.passes(service)
        #expect(service.waits.isEmpty && rig.runner.sent.isEmpty && rig.asks == 1)
    }

    @Test("A withdrawn wait gets no message, and one on another profile stays")
    func withdrawn() async throws {
        let rig = try Rig()
        let service = rig.service()
        for name in ["demo", "other"] {
            try service.setProfile(name: name, account: Self.account)
            _ = try await service.wait(sessionID: rig.session.id, profile: name, steps: ["use \(name)"])
        }
        #expect(try service.cancelWait(sessionID: rig.session.id, profile: "demo") == ["demo"])
        #expect(try service.cancelWait(sessionID: rig.session.id, profile: "demo") == [])
        try rig.write("account", Self.account)
        rig.clock += 60
        await Self.passes(service)
        #expect(rig.runner.sent.map(\.text) == [Self.notice("other", ["use other"])])
    }

    @Test("A busy session's message waits its turn")
    func busy() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        rig.runner.turn = "running"
        try rig.write("account", Self.account)
        rig.clock += 60
        await Self.passes(service)
        #expect(rig.runner.sent.isEmpty && service.waits.count == 1)
        // Signed in: the operator has nothing left to do, so the Inbox drops it.
        #expect(Self.card(service) == nil)
        rig.runner.turn = "idle"
        await Self.pass(service)
        #expect(rig.runner.sent.count == 1)
    }

    @Test("A sign-in that ends while the session is busy sends nothing")
    func endedWhileBusy() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        rig.runner.turn = "running"
        try rig.write("account", Self.account)
        rig.clock += 60
        await Self.passes(service)
        rig.remove("account")
        rig.runner.turn = "idle"
        rig.clock += 60
        await Self.passes(service)
        #expect(rig.runner.sent.isEmpty)
        #expect(Self.card(service)?["state"] == .string("signed_out"))
    }

    @Test("A send whose answer was lost goes again under the same id; one the runner refused under a new one")
    func retries() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        try rig.write("account", Self.account)
        rig.clock += 60
        for failure in [AgentRuntimeError.unavailable("no answer"), .runnerFailed("refused")] {
            rig.runner.failNext(failure)
            await Self.passes(service)
            #expect(rig.runner.sent.isEmpty && service.waits.count == 1)
            rig.clock += 60
        }
        await Self.passes(service)
        #expect(rig.runner.sent.count == 1)
        let ids = rig.runner.attempts
        try #require(ids.count == 3)
        #expect(ids[0] == ids[1] && ids[1] != ids[2])
    }

    @Test("Another account: the session isn't told, and the Inbox says which was found")
    func otherAccount() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        try rig.write("account", Self.otherAccount)
        #expect(try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"]))
        await Self.passes(service)
        #expect(rig.runner.sent.isEmpty)
        let card = try #require(Self.card(service))
        #expect(card["state"] == .string("other_account"))
        #expect(card["found_account"] == .string(Self.otherAccount))
        #expect(card["expected_account"] == .string(Self.account))
        #expect(card["message"]?.stringValue?.contains(Self.otherAccount) == true)

        // Correcting the number settles it without another ask.
        try service.setProfile(name: "demo", account: Self.otherAccount)
        await Self.pass(service)
        #expect(rig.runner.sent.count == 1)
    }

    @Test("A wait ends with its session", arguments: [SessionStatus.completed, .archived])
    func sessionGone(status: SessionStatus) async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        rig.appState.sessions[0].status = status
        try rig.write("account", Self.account)
        rig.clock += 60
        await Self.passes(service)
        #expect(service.waits.isEmpty && rig.runner.sent.isEmpty && rig.asks == 1)
        #expect(await Self.failure {
            _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        } != nil)
        #expect(await Self.failure { _ = try await service.wait(sessionID: UUID(), profile: "demo", steps: ["a"]) } != nil)
    }

    // MARK: - When Crow asks

    @Test("Crow asks when a modified time changes and once a minute, and only while something waits")
    func cadence() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        await Self.passes(service)
        #expect(rig.asks == 0)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        #expect(rig.asks == 1)
        rig.clock += 30
        await Self.passes(service)
        #expect(rig.asks == 1)
        // A new file in the cache is looked into at once.
        try rig.write("cache/new.json", Self.token)
        await Self.passes(service)
        #expect(rig.asks == 2)
        // The rest of one sign-in's writes are taken together.
        try rig.write("cache/second.json", Self.token)
        await Self.passes(service)
        #expect(rig.asks == 2)
        rig.clock += 5
        await Self.passes(service)
        #expect(rig.asks == 3)
        rig.clock += 59
        await Self.passes(service)
        #expect(rig.asks == 3)
        rig.clock += 1
        await Self.passes(service)
        #expect(rig.asks == 4)
        _ = try service.cancelWait(sessionID: rig.session.id, profile: nil)
        rig.clock += 600
        try rig.write("cache/third.json", Self.token)
        await Self.passes(service)
        #expect(rig.asks == 4)
    }

    @Test("Crow never opens a file in the cache: ones it couldn't read still count by their modified time")
    func unreadableCache() async throws {
        let rig = try Rig()
        let file = rig.cache.appendingPathComponent("token.json")
        try Data(Self.token.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let first = AWSSignInService.modifiedTimes(in: rig.cache)
        #expect(first.keys.sorted() == ["token.json"])
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        #expect(AWSSignInService.modifiedTimes(in: rig.cache) != first)
        #expect(AWSSignInService.modifiedTimes(in: rig.dir.appendingPathComponent("nope")).isEmpty)
    }

    @Test("Two sessions asking at once share one aws command")
    func sharedAsk() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        try rig.write("ask", "gated")
        async let first = service.check(profile: "demo")
        async let second = service.check(profile: "demo")
        try await Self.until("the ask") { rig.asks == 1 }
        try rig.write("open")
        _ = try await (first, second)
        #expect(rig.asks == 1)
    }

    @Test("No aws, no such profile, no answer and an odd failure each say so in plain words")
    func askProblems() async throws {
        let rig = try Rig()
        try rig.service().setProfile(name: "demo", account: Self.account)
        _ = try await rig.service().wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        for (ask, state) in [("missing", "no_profile"), ("slow", "no_answer"), ("odd", "failed")] {
            try rig.write("ask", ask)
            // Short only where it is meant to run out: a loaded machine is slow too.
            rig.askTimeout = ask == "slow" ? .milliseconds(300) : .seconds(20)
            let service = rig.service()
            _ = try await service.check(profile: "demo")
            #expect(Self.card(service)?["state"] == .string(state))
        }
        rig.hasAWS = false
        let without = rig.service()
        _ = try await without.check(profile: "demo")
        #expect(Self.card(without)?["message"] == .string(AWSSignIn.noCLIMessage))
        #expect(await Self.failure { _ = try await without.startLogin(profile: "demo", mode: .device) }
            == AWSSignIn.noCLIMessage)
    }

    @Test("The login shell's own AWS keys and profile don't answer for the named profile")
    func environment() async throws {
        let rig = try Rig()
        rig.shell = ["AWS_PROFILE": "wrong", "AWS_ACCESS_KEY_ID": "FAKEKEY", "AWS_CONFIG_FILE": "/fake/config"]
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.check(profile: "demo")
        let env = rig.read("env") ?? ""
        #expect(!env.contains("AWS_PROFILE=") && !env.contains("FAKEKEY"))
        #expect(env.contains("AWS_CONFIG_FILE=/fake/config"))
    }

    // MARK: - Signing in

    @Test("From a phone: the link and the code come back, the approval is noticed at once, the session is told")
    func deviceLogin() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        try rig.write("reaches", Self.account)
        let start = try await service.startLogin(profile: "demo", mode: .device)
        #expect(start.link == Self.filled && start.code == Self.code)
        #expect(rig.calls.last == "sso login --profile demo --use-device-code --no-browser")
        let card = try #require(Self.card(service))
        #expect(card["signing_in"]?.objectValue?["flow_id"] == .string(start.flowID))
        #expect(card["signing_in"]?.objectValue?["mode"] == .string("device"))
        // The clock stands still: only the end of the sign-in can prompt the ask.
        try rig.write("approved")
        try await Self.until("the message") { rig.runner.sent.count == 1 }
        #expect(service.runningFlowCount == 0)
    }

    @Test("On this Mac: the CLI opens the browser itself, and its link comes back without a code")
    func browserLogin() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        try rig.write("login", "browser")
        let start = try await service.startLogin(profile: "demo", mode: .browser)
        #expect(start.link.hasPrefix("https://oidc.us-east-1.amazonaws.com/") && start.code == nil)
        #expect(rig.calls.last == "sso login --profile demo")
        await service.shutdown()
        try await Self.until("the sign-in to stop") { service.runningFlowCount == 0 }
    }

    @Test("A sign-in to the wrong account doesn't tell the session")
    func loginToOtherAccount() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        try rig.write("reaches", Self.otherAccount)
        _ = try await service.startLogin(profile: "demo", mode: .device)
        try rig.write("approved")
        try await Self.until("the answer") { Self.card(service)?["state"] == .string("other_account") }
        await Self.passes(service)
        #expect(rig.runner.sent.isEmpty)
    }

    @Test("Cancelled: the aws process stops, and the card says it was cancelled")
    func cancelled() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        let start = try await service.startLogin(profile: "demo", mode: .device)
        try await Self.until("the pid") { rig.read("login.pid")?.hasSuffix("\n") == true }
        let pid = try #require(Int32((rig.read("login.pid") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(service.cancelLogin(flowID: start.flowID))
        try await Self.until("the sign-in to stop") { service.runningFlowCount == 0 }
        #expect(kill(pid, 0) != 0)
        #expect(Self.card(service)?["sign_in_error"]
            == .string(AWSSignIn.LoginProblem.cancelled.message(profile: "demo")))
        #expect(!service.cancelLogin(flowID: start.flowID))
    }

    @Test("Timed out, by Crow's clock or by AWS's: the card says it wasn't finished in time")
    func timedOut() async throws {
        let message = JSONValue.string(AWSSignIn.LoginProblem.timedOut.message(profile: "demo"))
        let byCrow = try Rig()
        byCrow.flowLifetime = .seconds(1)
        let service = byCrow.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: byCrow.session.id, profile: "demo", steps: ["a"])
        // On a loaded machine it can run out before the link is there.
        _ = try? await service.startLogin(profile: "demo", mode: .device)
        try await Self.until("the timeout") { Self.card(service)?["sign_in_error"] == message }

        let byAWS = try Rig()
        let second = byAWS.service()
        try second.setProfile(name: "demo", account: Self.account)
        _ = try await second.wait(sessionID: byAWS.session.id, profile: "demo", steps: ["a"])
        try byAWS.write("expired")
        _ = try await second.startLogin(profile: "demo", mode: .device)
        try byAWS.write("approved")
        try await Self.until("the end") { Self.card(second)?["sign_in_error"] == message }
    }

    @Test("No SSO set up, an old CLI, no link and a link that isn't AWS's each fail in plain words")
    func loginProblems() async throws {
        let rig = try Rig()
        try rig.service().setProfile(name: "demo", account: Self.account)
        _ = try await rig.service().wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        for (login, problem) in [
            ("nosso", AWSSignIn.LoginProblem.noSSO), ("old", .oldCLI), ("silent", .noLink), ("evil", .noLink),
        ] {
            try rig.write("login", login)
            rig.linkTimeout = problem == .noLink ? .seconds(1) : .seconds(30)
            let service = rig.service()
            let said = await Self.failure { _ = try await service.startLogin(profile: "demo", mode: .device) }
            #expect(said == problem.message(profile: "demo"), "\(login)")
            try await Self.until("the sign-in to stop") { service.runningFlowCount == 0 }
            #expect(Self.card(service)?["sign_in_error"] == .string(problem.message(profile: "demo")), "\(login)")
        }
    }

    @Test("One sign-in per profile: starting another replaces it, without calling it cancelled")
    func replaced() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        let first = try await service.startLogin(profile: "demo", mode: .device)
        let second = try await service.startLogin(profile: "demo", mode: .device)
        #expect(first.flowID != second.flowID)
        try await Self.until("the first to stop") { service.runningFlowCount == 1 }
        let card = try #require(Self.card(service))
        #expect(card["signing_in"]?.objectValue?["flow_id"] == .string(second.flowID))
        #expect(card["sign_in_error"] == .null)
        // Removing the profile stops its sign-in.
        _ = try service.removeProfile(name: "demo")
        try await Self.until("the second to stop") { service.runningFlowCount == 0 }
    }

    // MARK: - What stays private

    @Test("No link, code, token, ARN or account reaches a log line, an error or an Inbox entry it shouldn't")
    func nothingLeaks() async throws {
        let rig = try Rig()
        let service = rig.service()
        try rig.write("cache/token.json", Self.token)
        try service.setProfile(name: "demo", account: Self.account)
        _ = try await service.wait(sessionID: rig.session.id, profile: "demo", steps: ["a"])
        var said: [String] = []
        for ask in ["odd", "missing", ""] {
            try rig.write("ask", ask)
            _ = try await service.check(profile: "demo")
            said.append(try Self.text(.object(service.standingJSON("demo"))))
        }
        let first = try await service.startLogin(profile: "demo", mode: .device)
        said.append(try Self.text(service.inboxJSON()))
        said.append(try Self.text(.object(service.statusJSON())))
        #expect(service.cancelLogin(flowID: first.flowID))
        try await Self.until("the sign-in to stop") { service.runningFlowCount == 0 }
        try rig.write("login", "nosso")
        said.append(await Self.failure { _ = try await service.startLogin(profile: "demo", mode: .device) } ?? "")
        try await Self.until("the sign-in to stop") { service.runningFlowCount == 0 }
        said.append(try Self.text(service.inboxJSON()))
        try rig.write("account", Self.account)
        rig.clock += 60
        await Self.passes(service)
        #expect(rig.runner.sent.count == 1)
        said.append(contentsOf: rig.runner.sent.map(\.text))
        said.append(rig.read("support/aws-sign-in.json") ?? "")

        #expect(rig.logged.count >= 5)
        for line in rig.logged + said {
            for secret in [Self.code, "user_code", "device.sso", Self.token, "arn:aws", "assumed-role", "sso_start_url"] {
                #expect(!line.contains(secret), "\(secret) in: \(line)")
            }
        }
        for line in rig.logged { #expect(!line.contains(Self.account), "\(line)") }
    }
}

/// Which door may call what: an agent on the CLI can wait and ask, and only
/// the operator's web UI adds a profile or starts a sign-in (crow#2014).
@Suite("AWSSignInRPC", .serialized)
@MainActor
struct AWSSignInRPCTests {
    typealias Rig = AWSSignInServiceTests.Rig

    @Test("The CLI can't add or remove a profile, or start or cancel a sign-in; the web UI can")
    func webOnly() async throws {
        let rig = try Rig()
        let service = rig.service()
        let handlers = makeAWSSignInHandlers(service: service)
        let calls: [(String, [String: JSONValue])] = [
            ("aws-profile-set", ["name": .string("demo"), "account": .string(AWSSignInServiceTests.account)]),
            ("aws-login-start", ["profile": .string("demo"), "mode": .string("device")]),
            ("aws-login-cancel", ["flow_id": .string("nope")]),
            ("aws-profile-remove", ["name": .string("demo")]),
        ]
        for (method, params) in calls {
            let handler = try #require(handlers[method])
            #expect(await AWSSignInServiceTests.failure { _ = try await handler(params) } == AWSSignInRPC.webOnlyMessage)
        }
        #expect(service.profiles.isEmpty && rig.calls.isEmpty)
        for (method, params) in calls {
            let handler = try #require(handlers[method])
            let reply = try await RPCCaller.$isWebUI.withValue(true) { try await handler(params) }
            if method == "aws-login-start" {
                #expect(reply["url"] == .string(AWSSignInServiceTests.filled))
                #expect(reply["code"] == .string(AWSSignInServiceTests.code))
            }
        }
        try await AWSSignInServiceTests.until("the sign-in to stop") { service.runningFlowCount == 0 }
    }

    @Test("wait, check, cancel-wait and status over RPC")
    func agentCalls() async throws {
        let rig = try Rig()
        let service = rig.service()
        try service.setProfile(name: "demo", account: AWSSignInServiceTests.account)
        let handlers = makeAWSSignInHandlers(service: service)
        let id = JSONValue.string(rig.session.id.uuidString)
        let wait = try await handlers["aws-wait"]!([
            "session_id": id, "profile": .string("demo"), "steps": .array([.string("read the logs")]),
        ])
        #expect(wait["waiting"] == .bool(true) && wait["state"] == .string("signed_out"))
        let status = try await handlers["get-aws-sign-in"]!([:])
        #expect(status["waits"]?.arrayValue?.first?.objectValue?["steps"] == .array([.string("read the logs")]))
        #expect(status["waits"]?.arrayValue?.first?.objectValue?["session_name"] == .string("release"))
        try rig.write("account", AWSSignInServiceTests.account)
        let check = try await handlers["aws-check"]!(["profile": .string("demo")])
        #expect(check["signed_in"] == .bool(true) && check["found_account"] == .null)
        let gone = try await handlers["aws-wait-cancel"]!(["session_id": id])
        #expect(gone["cancelled"] == .array([.string("demo")]))

        for (method, params) in [
            ("aws-wait", ["session_id": id, "profile": .string("demo"), "steps": .array([])]),
            ("aws-wait", ["session_id": id, "profile": .string("demo"), "steps": .array([.int(1)])]),
            ("aws-wait", ["session_id": .string("x"), "profile": .string("demo"), "steps": .array([.string("a")])]),
            ("aws-check", ["profile": .string("--debug")]),
        ] as [(String, [String: JSONValue])] {
            #expect(await AWSSignInServiceTests.failure { _ = try await handlers[method]!(params) } != nil)
        }
        let none = makeAWSSignInHandlers(service: nil)
        #expect(await AWSSignInServiceTests.failure { _ = try await none["aws-check"]!(["profile": .string("demo")]) } != nil)
    }

    @Test("A remote peer can sign in from a phone, but not in this Mac's browser, nor touch the profiles")
    func remotePeers() {
        func denial(_ method: String, _ params: [String: JSONValue] = [:]) -> String? {
            RPCWebSocketHandler.localOnlyDenial(
                for: JSONRPCRequest(id: 1, method: method, params: params), devRoot: "/nonexistent")
        }
        #expect(denial("aws-profile-set") != nil && denial("aws-profile-remove") != nil)
        #expect(denial("aws-login-start", ["mode": .string("browser")]) != nil)
        #expect(denial("aws-login-start", ["mode": .string("device")]) == nil)
        for method in ["get-aws-sign-in", "aws-check", "aws-wait", "aws-wait-cancel", "aws-login-cancel"] {
            #expect(denial(method) == nil, "\(method)")
        }
        #expect(WebSocketDeflate.uncompressedMethods.contains("aws-login-start"))
    }

    @Test("A file that can't be read is kept aside, and Crow starts with no profile")
    func corruptStore() throws {
        let rig = try Rig()
        try FileManager.default.createDirectory(
            at: rig.storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: rig.storeURL)
        #expect(rig.service().profiles.isEmpty)
        #expect(FileManager.default.fileExists(atPath: rig.storeURL.path + ".corrupt"))
        #expect(rig.logged.count == 1)
    }
}
#endif
