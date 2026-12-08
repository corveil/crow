#if os(macOS)
import CrowCore
import CrowEngine
import CrowIPC
import Foundation
import Testing

@testable import CrowDaemon

/// Claude sign-in flows and account status in crowd (crow#1616), against a
/// fake `claude` script and a fake probe: no real Claude Code, no network, no
/// credential. Every process the service starts runs in a temp dir.
@Suite("ClaudeAuthFlow", .serialized)
struct ClaudeAuthFlowTests {

    /// The fake `claude`. `FAKE_DIR` is where it keeps state; `FAKE_LOGIN`
    /// picks how `auth login` behaves.
    static let fakeClaude = #"""
        #!/bin/sh
        dir="$FAKE_DIR"
        case "$1 $2" in
        "auth status")
          echo status >> "$dir/status-calls"
          if [ -f "$dir/logged-in" ]; then echo '{"loggedIn":true,"authMethod":"claude.ai"}'; else echo '{"loggedIn":false}'; fi
          exit 0 ;;
        "auth logout")
          rm -f "$dir/logged-in"
          exit "${FAKE_LOGOUT_EXIT:-0}" ;;
        "auth login")
          echo "$3" > "$dir/login-method"
          pwd > "$dir/login-cwd"
          env > "$dir/login-env"
          case "$FAKE_LOGIN" in
          code)
            echo "Opening the browser. If it doesn't open, visit:"
            echo "   https://claude.ai/oauth/authorize?code=true&state=abc   "
            "$BROWSER" "https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A54545%2Fcallback"
            IFS= read -r code
            printf '%s\n' "$code" >> "$dir/codes"
            [ "$FAKE_SIGNS_IN" = 1 ] && touch "$dir/logged-in"
            exit "${FAKE_LOGIN_EXIT:-0}" ;;
          callback)
            "$BROWSER" "https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A54545%2Fcallback"
            echo "https://claude.ai/oauth/authorize?code=true&state=abc"
            # The browser's callback signs in; the test plays it with a file.
            while [ ! -f "$dir/callback" ]; do sleep 0.05; done
            touch "$dir/logged-in"
            exit 0 ;;
          group)
            # A helper that ignores SIGTERM, in the CLI's process group.
            sh -c 'trap "" TERM; echo $$ > "$0/helper.pid"; while :; do sleep 1; done' "$dir" &
            echo "https://claude.ai/oauth/authorize?code=true"
            echo $$ > "$dir/login.pid"
            while :; do sleep 1; done ;;
          badlink)
            echo "https://evil.example.test/oauth/authorize"
            echo "http://claude.ai/oauth/authorize"
            echo "https://user:pw@claude.ai/oauth/authorize"
            "$BROWSER" "https://claude.ai.evil.test/x"
            while :; do sleep 1; done ;;
          hyperlink)
            # What Claude Code prints, even behind a pipe, when its environment
            # says the terminal supports hyperlinks: the link wrapped in OSC 8.
            echo "If the browser didn't open, visit:"
            link="https://claude.ai/oauth/authorize?code=true&state=abc"
            printf '\033]8;;%s\007%s\033]8;;\007\n' "$link" "$link"
            IFS= read -r code
            printf '%s\n' "$code" >> "$dir/codes"
            touch "$dir/logged-in"
            exit 0 ;;
          quits)
            echo "not a link"
            exit 1 ;;
          esac ;;
        esac
        exit 3
        """#

    /// The fake probe (`/bin/sh probe.sh --probe --claude <path>`): `hello`, then one probe line.
    static let fakeProbe = #"""
        #!/bin/sh
        echo '{"type":"hello","protocol":1}'
        echo probe >> "$FAKE_DIR/probe-calls"
        if [ -f "$FAKE_DIR/logged-in" ]; then
          echo '{"type":"probe","ok":true,"account":{"email":"op@example.test","organization":"Example","subscription_type":"claude_max_subscription","token_source":"claude.ai","api_key_source":null,"api_provider":"firstParty"},"usage":{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":42,"resets_at":null}},"session":{"total_cost_usd":1}}}'
        else
          echo '{"type":"probe","ok":true,"account":{"token_source":"none","api_provider":"firstParty"},"usage":null}'
        fi
        """#

    /// One test's sandbox: a dir with the fake `claude` and probe, and a host.
    final class Rig: @unchecked Sendable {
        let dir: URL
        let claude: URL
        let probe: URL
        var env: [String: String]
        var workspaces: [WorkspaceInfo] = []
        let frames = Frames()

        init(login: String = "code", signsIn: Bool = true, extra: [String: String] = [:]) throws {
            dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("crow-claude-auth-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            claude = dir.appendingPathComponent("claude")
            probe = dir.appendingPathComponent("probe.sh")
            try Data(ClaudeAuthFlowTests.fakeClaude.utf8).write(to: claude)
            try Data(ClaudeAuthFlowTests.fakeProbe.utf8).write(to: probe)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
            env = [
                "PATH": "/usr/bin:/bin", "HOME": dir.path, "FAKE_DIR": dir.path, "FAKE_LOGIN": login,
                "FAKE_SIGNS_IN": signsIn ? "1" : "0",
                // A parent Claude Code session's variables: never passed on.
                "CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "parent", "CLAUDE_CODE_ENTRYPOINT": "cli",
            ].merging(extra) { $1 }
        }

        func host(probe withProbe: Bool = true, linkTimeout: Duration = .seconds(10)) -> ClaudeAuthService.Host {
            let claudePath = claude.path, probePath = probe.path, home = dir.path
            var host = ClaudeAuthService.Host(
                findClaude: { claudePath },
                probeCommand: { withProbe ? ["/bin/sh", probePath] : nil },
                loginEnv: { [env] in env },
                workspaces: { [workspaces] in workspaces },
                home: home,
                processEnvironment: { account, base in
                    AgentRuntimeEnvironment.claudeProcessEnvironment(
                        account: account, base: base, home: home, readFile: { _ in nil })
                })
            host.tempRoot = dir
            host.linkTimeout = linkTimeout
            host.captureGrace = .milliseconds(300)
            host.capturePoll = .milliseconds(20)
            return host
        }

        func service(probe: Bool = true, linkTimeout: Duration = .seconds(10)) -> ClaudeAuthService {
            let frames = self.frames
            return ClaudeAuthService(
                host: host(probe: probe, linkTimeout: linkTimeout), push: { await frames.add($0) })
        }

        func read(_ name: String) -> String? {
            (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8))
        }

        func exists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
        }

        func remove(_ name: String) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }

        func touch(_ name: String) {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data())
        }

        deinit { try? FileManager.default.removeItem(at: dir) }
    }

    actor Frames {
        var all: [[String: JSONValue]] = []
        func add(_ text: String) {
            if let data = text.data(using: .utf8),
               let object = try? JSONDecoder().decode([String: JSONValue].self, from: data) {
                all.append(object)
            }
        }
        /// The params of `claude-auth-changed` pushes so far.
        var changes: [[String: JSONValue]] {
            all.filter { $0["method"]?.stringValue == "claude-auth-changed" }.compactMap { $0["params"]?.objectValue }
        }
    }

    static func until(
        _ what: String, timeout: Duration = .seconds(10), _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("timed out waiting for \(what)")
        throw CancellationError()
    }

    static func message(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    static func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    // MARK: - Sign-in

    @Test("A printed link and a pasted code: the code reaches claude's stdin once")
    func codeFlow() async throws {
        let rig = try Rig()
        let service = rig.service()
        let start = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
        #expect(start.url == "https://claude.ai/oauth/authorize?code=true&state=abc")
        #expect(start.acceptsCode)
        #expect(rig.read("login-method") == "--claudeai\n")

        // A bad code is refused before anything is sent.
        for bad in ["", "   ", "two words"] {
            await #expect(throws: (any Error).self) { try await service.submitCode(flowID: start.flowID, code: bad) }
        }
        do {
            try await service.submitCode(flowID: start.flowID, code: "with space")
            Issue.record("accepted a code with whitespace")
        } catch {
            #expect(Self.message(error) == ClaudeAuth.badCodeMessage)
        }

        try await service.submitCode(flowID: start.flowID, code: "  the-code#state  ")
        do {
            try await service.submitCode(flowID: start.flowID, code: "again")
            Issue.record("a second code was accepted")
        } catch {
            #expect(Self.message(error) == ClaudeAuth.codeAlreadySentMessage
                || Self.message(error) == ClaudeAuthService.unknownFlowMessage)
        }
        try await Self.until("the flow to end") { await rig.frames.changes.count == 1 }
        #expect(rig.read("codes") == "the-code#state\n")
        let change = await rig.frames.changes[0]
        #expect(change["state"]?.stringValue == "signed_in")
        #expect(change["account"]?.stringValue == "default")
        #expect(change["flow_id"]?.stringValue == start.flowID)
        #expect(change["error"] == nil)
        #expect(await service.runningFlowCount == 0)
        // The flow's private dir is gone.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: rig.dir.path)
            .filter { $0.hasPrefix("crow-claude-signin-") }
        #expect(leftovers.isEmpty)
    }

    @Test("A link printed as an OSC 8 hyperlink still reaches a code-paste sign-in")
    func hyperlinkedLink() async throws {
        let rig = try Rig(login: "hyperlink")
        let service = rig.service()
        let start = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
        #expect(start.url == "https://claude.ai/oauth/authorize?code=true&state=abc")
        #expect(start.acceptsCode)
        try await service.submitCode(flowID: start.flowID, code: "the-code#state")
        try await Self.until("the flow to end") { await rig.frames.changes.count == 1 }
        #expect(rig.read("codes") == "the-code#state\n")
        #expect(await rig.frames.changes[0]["state"]?.stringValue == "signed_in")
    }

    @Test("claude gets the account's environment: no parent session, entrypoint crow, BROWSER the helper")
    func loginEnvironment() async throws {
        let rig = try Rig(extra: [
            "ANTHROPIC_BASE_URL": "https://proxy.example.test",
            "ANTHROPIC_CUSTOM_HEADERS": "X-Key: sk-citadel-TESTTESTTEST",
            "CLAUDE_CODE_AUTO_MODE_SERVER": "1",
        ])
        let other = rig.dir.appendingPathComponent("claude-work").path
        rig.workspaces = [WorkspaceInfo(name: "Work", sessionEnv: ["CLAUDE_CONFIG_DIR": other])]
        let service = rig.service()
        let accounts = ClaudeAccounts.resolve(workspaces: rig.workspaces, loginEnv: rig.env, home: rig.dir.path)
        let work = try #require(accounts.first { !$0.isDefault })
        let start = try await service.startLogin(accountID: work.id, method: .console, callback: .client)
        try await Self.until("the CLI to record its env") { rig.exists("login-env") }
        let env = rig.read("login-env") ?? ""
        let lines = Set(env.split(separator: "\n").map(String.init))
        #expect(lines.contains("CLAUDE_CODE_ENTRYPOINT=crow"))
        #expect(lines.contains("CLAUDE_CONFIG_DIR=\(other)"))
        #expect(lines.contains("HOME=\(rig.dir.path)"))
        #expect(!env.contains("CLAUDECODE="))
        #expect(!env.contains("CLAUDE_CODE_SESSION_ID="))
        // A gateway's variables are Crow's to set, and only for a runner.
        #expect(!env.contains("ANTHROPIC_BASE_URL=") && !env.contains("ANTHROPIC_CUSTOM_HEADERS="))
        #expect(!env.contains("CLAUDE_CODE_AUTO_MODE_SERVER=") && !env.contains("sk-citadel"))
        #expect(lines.contains { $0.hasPrefix("BROWSER=\(rig.dir.path)/crow-claude-signin-") && $0.hasSuffix("/browser") })
        #expect(rig.read("login-method") == "--console\n")
        let cwd = rig.read("login-cwd") ?? ""
        #expect(cwd.contains("crow-claude-signin-"))
        #expect(await service.cancel(flowID: start.flowID))
    }

    @Test("A server callback uses the captured link and takes no code; a client callback the printed one")
    func serverCallback() async throws {
        let rig = try Rig(login: "callback")
        let service = rig.service()
        let start = try await service.startLogin(accountID: "default", method: .claudeai, callback: .server)
        #expect(start.url.contains("redirect_uri=http%3A%2F%2Flocalhost"))
        #expect(!start.acceptsCode)
        do {
            try await service.submitCode(flowID: start.flowID, code: "x")
            Issue.record("a server-callback flow took a code")
        } catch {
            #expect(Self.message(error) == ClaudeAuthService.noCodeMessage)
        }
        rig.touch("callback")
        try await Self.until("the flow to end") { await rig.frames.changes.count == 1 }
        #expect(await rig.frames.changes[0]["state"]?.stringValue == "signed_in")

        rig.remove("callback")
        let client = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
        #expect(client.url == "https://claude.ai/oauth/authorize?code=true&state=abc")
        #expect(client.acceptsCode)
        await service.cancel(flowID: client.flowID)
        try await Self.until("the cancel to be reported") { await rig.frames.changes.count == 2 }
        #expect(await rig.frames.changes[1]["state"]?.stringValue == "cancelled")
    }

    @Test("Cancel stops the whole process group, force-killing a helper that ignores SIGTERM")
    func cancelKillsGroup() async throws {
        let rig = try Rig(login: "group")
        let service = rig.service()
        let start = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
        try await Self.until("the pids") { rig.exists("helper.pid") && rig.exists("login.pid") }
        let helper = try #require(Int32((rig.read("helper.pid") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)))
        let login = try #require(Int32((rig.read("login.pid") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(Self.alive(helper) && Self.alive(login))
        #expect(await service.cancel(flowID: start.flowID))
        try await Self.until("claude to stop") { !Self.alive(login) }
        // SIGKILL follows ClaudeAuth.killGrace (3 s) after the SIGTERM.
        try await Self.until("the helper to be force-killed", timeout: .seconds(8)) { !Self.alive(helper) }
        try await Self.until("the cancel to be reported") { await rig.frames.changes.count == 1 }
        let change = await rig.frames.changes[0]
        #expect(change["state"]?.stringValue == "cancelled")
        #expect(await service.runningFlowCount == 0)
        #expect(await service.cancel(flowID: start.flowID) == false)
    }

    @Test("Shutdown returns only once the group is gone, force-killing a helper that ignores SIGTERM")
    func shutdownKillsGroup() async throws {
        let rig = try Rig(login: "group")
        let service = rig.service()
        _ = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
        try await Self.until("the pids") { rig.exists("helper.pid") && rig.exists("login.pid") }
        let helper = try #require(Int32((rig.read("helper.pid") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(Self.alive(helper))
        await service.shutdown()
        // The SIGKILL was sent before shutdown returned; allow only for the
        // orphaned helper to be reaped.
        try await Self.until("the helper to be gone", timeout: .seconds(1)) { !Self.alive(helper) }
    }

    @Test("Bad links never come back: the flow times out to 'stopped before it showed a sign-in link'")
    func badLinksTimeOut() async throws {
        let rig = try Rig(login: "badlink")
        let service = rig.service(linkTimeout: .seconds(1))
        for callback in [ClaudeAuth.Callback.client, .server] {
            do {
                _ = try await service.startLogin(accountID: "default", method: .claudeai, callback: callback)
                Issue.record("a bad link was returned")
            } catch {
                #expect(Self.message(error) == ClaudeAuth.stoppedBeforeLinkMessage)
            }
        }
        try await Self.until("both flows to end") { await rig.frames.changes.count == 2 }
        for change in await rig.frames.changes {
            #expect(change["state"]?.stringValue == "failed")
            #expect(change["error"]?.stringValue == ClaudeAuth.stoppedBeforeLinkMessage)
        }
    }

    @Test("A CLI that exits before a link fails the start; the change is still reported")
    func quitsBeforeLink() async throws {
        let rig = try Rig(login: "quits")
        let service = rig.service()
        do {
            _ = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
            Issue.record("expected a failure")
        } catch {
            #expect(Self.message(error) == ClaudeAuth.stoppedBeforeLinkMessage)
        }
        try await Self.until("the change") { await rig.frames.changes.count == 1 }
        #expect(await rig.frames.changes[0]["error"]?.stringValue == ClaudeAuth.stoppedBeforeLinkMessage)
    }

    @Test("auth status --json with loggedIn: false after exit 0 fails the flow")
    func notSignedInAfterLogin() async throws {
        let rig = try Rig(signsIn: false)
        let service = rig.service()
        let start = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
        try await service.submitCode(flowID: start.flowID, code: "the-code")
        try await Self.until("the flow to end") { await rig.frames.changes.count == 1 }
        let change = await rig.frames.changes[0]
        #expect(change["state"]?.stringValue == "failed")
        #expect(change["error"]?.stringValue == ClaudeAuth.notSignedInAfterLoginMessage)
    }

    @Test("A non-zero exit fails the flow with 'could not finish sign-in'")
    func loginExitFails() async throws {
        let rig = try Rig(extra: ["FAKE_LOGIN_EXIT": "1"])
        let service = rig.service()
        let start = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
        try await service.submitCode(flowID: start.flowID, code: "the-code")
        try await Self.until("the flow to end") { await rig.frames.changes.count == 1 }
        #expect(await rig.frames.changes[0]["error"]?.stringValue == ClaudeAuth.loginFailedMessage)
    }

    @Test("One flow per account: a second start replaces the first")
    func oneFlowPerAccount() async throws {
        let rig = try Rig(login: "group")
        let service = rig.service()
        let first = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
        let second = try await service.startLogin(accountID: "default", method: .claudeai, callback: .client)
        #expect(first.flowID != second.flowID)
        try await Self.until("the first to be reported cancelled") {
            await rig.frames.changes.contains { $0["flow_id"]?.stringValue == first.flowID }
        }
        #expect(await service.runningFlowCount == 1)
        await service.shutdown()
        try await Self.until("shutdown to stop it") { await service.runningFlowCount == 0 }
    }

    @Test("Unknown accounts and flows are refused")
    func unknowns() async throws {
        let rig = try Rig()
        let service = rig.service()
        await #expect(throws: (any Error).self) {
            _ = try await service.startLogin(accountID: "dir-nope", method: .claudeai, callback: .client)
        }
        await #expect(throws: (any Error).self) { try await service.submitCode(flowID: "nope", code: "x") }
        #expect(await service.cancel(flowID: "nope") == false)
    }

    // MARK: - Sign-out

    @Test("Sign-out runs claude auth logout, reports it, and the next status reads signed out")
    func logout() async throws {
        let rig = try Rig()
        rig.touch("logged-in")
        let service = rig.service()
        #expect(await service.status().accounts[0].signedIn)
        try await service.logout(accountID: "default")
        #expect(!rig.exists("logged-in"))
        try await Self.until("the change") { await rig.frames.changes.count == 1 }
        #expect(await rig.frames.changes[0]["state"]?.stringValue == "signed_out")
        #expect(await service.status().accounts[0].signedIn == false)

        let failing = try Rig(extra: ["FAKE_LOGOUT_EXIT": "1"])
        do {
            try await failing.service().logout(accountID: "default")
            Issue.record("expected a failure")
        } catch {
            #expect(Self.message(error) == ClaudeAuth.logoutFailedMessage)
        }
    }

    // MARK: - Status

    @Test("Status: signed in with a plan label, email and usage; one row per workspace config dir")
    func status() async throws {
        let rig = try Rig()
        rig.touch("logged-in")
        rig.workspaces = [
            WorkspaceInfo(name: "Beta", sessionEnv: ["CLAUDE_CONFIG_DIR": rig.dir.appendingPathComponent("w").path]),
            WorkspaceInfo(
                name: "Alpha", sessionEnv: ["CLAUDE_CONFIG_DIR": rig.dir.appendingPathComponent("w").path],
                gateway: WorkspaceGateway(baseURL: "https://gw.example.test/v1", customHeaders: ["X": "op://a/b/c"])),
            WorkspaceInfo(name: "GW", sessionEnv: ["CLAUDE_CONFIG_DIR": rig.dir.appendingPathComponent("g").path],
                          gateway: WorkspaceGateway(baseURL: "https://gw.example.test/v1", customHeaders: [:])),
        ]
        let service = rig.service()
        let json = await service.statusJSON()
        let rows = try #require(json["accounts"]?.arrayValue)
        let accounts = rows.compactMap { $0.objectValue }
        #expect(accounts.map { $0["name"]?.stringValue } == ["Default", "Alpha, Beta", "GW"])
        let first = accounts[0]
        #expect(first["account"]?.stringValue == "default")
        #expect(first["signed_in"]?.boolValue == true)
        #expect(first["method"]?.stringValue == "subscription")
        #expect(first["label"]?.stringValue == "Claude Max Subscription")
        #expect(first["email"]?.stringValue == "op@example.test")
        #expect(first["usage"]?.objectValue?["rate_limits_available"]?.boolValue == true)
        #expect(first["usage"]?.objectValue?["rate_limits"]?.objectValue?["five_hour"] != nil)
        #expect(first["usage"]?.objectValue?["session"] == nil) // only plan rate limits
        #expect(first["signing_in"]?.boolValue == false)
        // Mixed gateway / no gateway: the account's own login decides.
        #expect(accounts[1]["label"]?.stringValue == "Claude Max Subscription")
        #expect(accounts[2]["method"]?.stringValue == "custom_endpoint")
        #expect(accounts[2]["label"]?.stringValue == "Gateway (gw.example.test)")
        #expect(json["claude_found"]?.boolValue == true)
        // No path anywhere in the payload.
        let text = String(decoding: try JSONEncoder().encode(JSONValue.object(json)), as: UTF8.self)
        #expect(!text.contains(rig.dir.path))
        #expect(!text.contains("op://"))
    }

    @Test("Status is cached, and a sign-in, refresh or replaced claude drops the cache")
    func caching() async throws {
        let rig = try Rig()
        let service = rig.service()
        _ = await service.status()
        _ = await service.status()
        #expect(rig.read("status-calls")?.split(separator: "\n").count == 1)
        _ = await service.status(refresh: true)
        #expect(rig.read("status-calls")?.split(separator: "\n").count == 2)
        await service.invalidate()
        _ = await service.status()
        #expect(rig.read("status-calls")?.split(separator: "\n").count == 3)
    }

    @Test("Signed out reads as signed out; with no probe there is no label or usage")
    func signedOutAndNoProbe() async throws {
        let rig = try Rig()
        let out = await rig.service().statusJSON()
        let row = try #require(out["accounts"]?.arrayValue?.first?.objectValue)
        #expect(row["signed_in"]?.boolValue == false)
        #expect(row["method"] == .null && row["label"] == .null)

        rig.touch("logged-in")
        let noProbe = await rig.service(probe: false).statusJSON()
        let r = try #require(noProbe["accounts"]?.arrayValue?.first?.objectValue)
        #expect(r["signed_in"]?.boolValue == true)
        #expect(r["label"] == .null && r["usage"] == .null && r["email"] == .null)
    }

    @Test("A login-shell ANTHROPIC_BASE_URL that no session gets doesn't make the row a custom endpoint")
    func loginShellBaseURL() async throws {
        let rig = try Rig(extra: [
            "ANTHROPIC_BASE_URL": "https://proxy.example.test",
            "ANTHROPIC_CUSTOM_HEADERS": "X-Key: sk-citadel-TESTTESTTEST",
        ])
        rig.touch("logged-in")
        let out = await rig.service().statusJSON()
        let row = try #require(out["accounts"]?.arrayValue?.first?.objectValue)
        // What an SDK runner without a gateway gets: no base URL, so the plan.
        #expect(row["method"]?.stringValue == "subscription")
        #expect(row["label"]?.stringValue == "Claude Max Subscription")
    }

    @Test("No claude: every account says so")
    func noClaude() async throws {
        let rig = try Rig()
        var host = rig.host()
        host.findClaude = { nil }
        let json = await ClaudeAuthService(host: host).statusJSON()
        #expect(json["claude_found"]?.boolValue == false)
        let row = try #require(json["accounts"]?.arrayValue?.first?.objectValue)
        #expect(row["problem"]?.stringValue == ClaudeAuthService.notFoundProblem)
        await #expect(throws: (any Error).self) {
            _ = try await ClaudeAuthService(host: host).startLogin(accountID: "default", method: .claudeai, callback: .client)
        }
    }

    // MARK: - RPC

    @Test("A remote peer's sign-in always uses a client callback")
    func remoteCallback() {
        let request = JSONRPCRequest(
            id: 1, method: "claude-auth-login-start",
            params: ["account": .string("default"), "callback": .string("server")])
        #expect(ClaudeAuthRPC.forRemotePeer(request).params?["callback"] == .string("client"))
        #expect(ClaudeAuthRPC.forRemotePeer(request).params?["account"] == .string("default"))
        let other = JSONRPCRequest(id: 2, method: "claude-auth-status", params: ["refresh": .bool(true)])
        #expect(ClaudeAuthRPC.forRemotePeer(other).params == other.params)
    }

    @Test("The sign-in RPCs are not local-only")
    func notLocalOnly() {
        for method in ["claude-auth-status", "claude-auth-login-start", "claude-auth-login-code",
                       "claude-auth-login-cancel", "claude-auth-logout"] {
            #expect(RPCWebSocketHandler.localOnlyDenial(
                for: JSONRPCRequest(id: 1, method: method, params: [:]), devRoot: "/nonexistent") == nil, "\(method)")
        }
    }

    @Test("Handlers validate their params and never echo the code")
    func handlers() async throws {
        let rig = try Rig()
        let handlers = makeClaudeAuthHandlers(service: rig.service())
        await #expect(throws: (any Error).self) {
            _ = try await handlers["claude-auth-login-start"]!(["account": .string("default"), "method": .string("magic")])
        }
        await #expect(throws: (any Error).self) {
            _ = try await handlers["claude-auth-login-start"]!(["account": .string("default"), "callback": .string("x")])
        }
        await #expect(throws: (any Error).self) { _ = try await handlers["claude-auth-status"]!(["refresh": .string("y")]) }
        do {
            _ = try await handlers["claude-auth-login-code"]!(["flow_id": .string("nope"), "code": .string("secret-code-123")])
        } catch {
            #expect(!Self.message(error).contains("secret-code-123"))
        }
        let start = try await handlers["claude-auth-login-start"]!(["account": .string("default")])
        #expect(start["accepts_code"]?.boolValue == true)
        let flow = try #require(start["flow_id"]?.stringValue)
        let sent = try await handlers["claude-auth-login-code"]!(["flow_id": .string(flow), "code": .string("c0de")])
        #expect(sent == ["accepted": .bool(true)])
        let none = makeClaudeAuthHandlers(service: nil)
        await #expect(throws: (any Error).self) { _ = try await none["claude-auth-status"]!([:]) }
    }
}
#endif
